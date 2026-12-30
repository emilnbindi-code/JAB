//+------------------------------------------------------------------+
//| JABReporter.mq5                                                   |
//| Reporter for the Bots page in JAB.                                |
//| About once a minute it posts the account figures, one line per    |
//| bot (grouped by magic number), the open trades with their stop    |
//| and target, the last closed trades, and this chart's candles.     |
//|                                                                   |
//| With AllowControl off (the default) it is read-only: it never     |
//| opens, changes or closes a trade.                                 |
//| With AllowControl on it carries out commands sent from JAB:       |
//| close one trade, close everything and pause the bots, resume,     |
//| and, with AllowOpen also on, open one trade at the market with a  |
//| stop. JAB has its own switch for opening, off until you turn it   |
//| on there. On a real-money account it refuses to open anything     |
//| unless AllowLiveOrders is set to true. It never moves a stop.     |
//+------------------------------------------------------------------+
#property copyright "JAB"
#property version   "1.21"
#property description "Reports to the JAB Bots page. With AllowControl on it closes trades when told to from JAB and, with AllowOpen on, opens them. Demo accounts only unless AllowLiveOrders is on."

#include <Trade\Trade.mqh>

// Your Feed ID and Write key live in JABReporterKeys.mqh, beside this file, so updating the reporter never wipes them.
#include "JABReporterKeys.mqh"
// Whether trade controls start switched on is set in JABReporterOptions.mqh, for the same reason.
#include "JABReporterOptions.mqh"
// Options added later get a safe default here, so an older options file still compiles.
#ifndef JAB_EXPORT_SYMBOLS
#define JAB_EXPORT_SYMBOLS ""
#endif
// Markets checked each day for the IBS and RSI(2) setups shown in the Telegram report. Same list as the export unless set.
#ifndef JAB_SIGNAL_SYMBOLS
#define JAB_SIGNAL_SYMBOLS JAB_EXPORT_SYMBOLS
#endif
#ifndef JAB_EXPORT_BARS
#define JAB_EXPORT_BARS 3000
#endif
#ifndef JAB_ALLOW_OPEN
#define JAB_ALLOW_OPEN true
#endif
#define JAB_ORDER_MAGIC 52200001   // trades opened from JAB carry this number, so they show as their own line

input string RelayUrl    = "https://lewtswremsypdxfaxick.supabase.co";    // Relay address (the JAB project)
input string RelayKey    = "sb_publishable_ki-FnTMnxbYVHpMIek227g_mWK8YXJV";    // Relay public key (public by design, same as in the JAB page)
input string FeedId      = JAB_FEED_ID;    // Feed ID (saved in JABReporterKeys.mqh)
input string WriteKey    = JAB_WRITE_KEY;  // Write key (saved in JABReporterKeys.mqh)
input string BotNames    = "";    // Names by magic number, e.g. 1001=Gold breakout;1002=NAS range
input int    IntervalSec = 60;    // Seconds between reports (minimum 30)
input int    ChartBars   = 120;   // Candles of this chart to send (0 = none, maximum 160)
input int    HistoryDays = 30;    // Days of closed trades behind the counts and curves
input bool   AllowControl   = JAB_ALLOW_CONTROL; // Let JAB close trades through this reporter (default set in JABReporterOptions.mqh)
input int    ControlPollSec = 5;     // With AllowControl on: seconds between checks for a command (2 to 30)
input bool   AllowOpen       = JAB_ALLOW_OPEN; // With AllowControl on: also open trades sent from JAB (JAB has its own switch)
input bool   AllowLiveOrders = false; // Open trades on a REAL-money account too (off = demo accounts only)

#define JAB_PAUSE_FLAG "JAB_PAUSED"   // terminal global variable: set while the bots are paused from JAB

struct BotAgg
{
   long   magic;
   string name;
   string symbol;
   double day;
   double week;
   double run;
   int    trades;
   int    wins;
   int    open;
   double curve[];
};

BotAgg g_bots[];
long   g_posId[];
long   g_posMagic[];
int    g_lastCode = 0;
int    g_lastCtlCode = 0;
datetime g_lastPush = 0;
string g_lastGuard = "";
CTrade g_trade;
bool   g_exportDone = false;
string g_signals = "";
datetime g_signalsAt = 0;
int    g_exportTries = 0;

//+------------------------------------------------------------------+
int OnInit()
{
   if(StringLen(RelayUrl) < 12 || StringLen(RelayKey) < 16 || StringLen(FeedId) < 8 || StringLen(WriteKey) < 16)
   {
      Print("JABReporter: fill in RelayUrl, RelayKey, FeedId and WriteKey in the inputs.");
      return(INIT_PARAMETERS_INCORRECT);
   }
   if(AllowControl)
   {
      EventSetTimer((int)MathMin(30, MathMax(2, ControlPollSec)));
      Print("JABReporter: trade controls are ON. JAB can close trades through this reporter. It cannot open one.");
   }
   else
      EventSetTimer(MathMax(30, IntervalSec));
   Push();
   return(INIT_SUCCEEDED);
}

void OnDeinit(const int reason) { EventKillTimer(); }
void OnTimer()
{
   if(!g_exportDone) ExportHistory();
   if(AllowControl) Control();
   if(TimeLocal() - g_lastPush >= MathMax(30, IntervalSec)) Push();
}
void OnTick() { /* nothing: this program acts on its timer only */ }

//+------------------------------------------------------------------+
string Esc(string s)
{
   StringReplace(s, "\\", "\\\\");
   StringReplace(s, "\"", "\\\"");
   StringReplace(s, "\r", " ");
   StringReplace(s, "\n", " ");
   StringReplace(s, "\t", " ");
   return s;
}

string Num(double v, int digits = 2)
{
   if(!MathIsValidNumber(v)) return "0";
   return DoubleToString(v, digits);
}

string TrimUrl(string u)
{
   while(StringLen(u) > 0 && StringGetCharacter(u, StringLen(u) - 1) == '/')
      u = StringSubstr(u, 0, StringLen(u) - 1);
   return u;
}

int BotIndex(long magic)
{
   int n = ArraySize(g_bots);
   for(int i = 0; i < n; i++)
      if(g_bots[i].magic == magic) return i;
   ArrayResize(g_bots, n + 1);
   g_bots[n].magic  = magic;
   g_bots[n].name   = "";
   g_bots[n].symbol = "";
   g_bots[n].day    = 0;
   g_bots[n].week   = 0;
   g_bots[n].run    = 0;
   g_bots[n].trades = 0;
   g_bots[n].wins   = 0;
   g_bots[n].open   = 0;
   ArrayResize(g_bots[n].curve, 0);
   return n;
}

// Names for the bots already on this account, so nothing has to be typed in. BotNames overrides these.
string KnownName(long m)
{
   if(m == JAB_ORDER_MAGIC) return "Orders from JAB";
   if(m == 26120201) return "Nasdaq Fib Trend";
   if(m >= 990500 && m < 990600) return "IBS Forward";
   if(m > 770000 && m <= 770012)
   {
      string leones[] = {"", "Leones S1 Zone retest", "Leones S2 Gap box", "Leones S3 Liquidity trap", "Leones S4 Key-level range",
                         "Leones S5", "Leones S6 Fib pullback", "Leones S7 Trend continuation", "Leones S8 Range fade",
                         "Leones S9 Trendline breakout", "Leones S10 Wickless retest", "Leones S11 New York sweep", "Leones S12 Two-BOS limit"};
      return leones[(int)(m - 770000)];
   }
   if(m > 77000 && m <= 77016)
   {
      string lab[] = {"", "Lab 1 Donchian breakout", "Lab 2 EMA 20/100 cross", "Lab 3 Momentum", "Lab 4 Connors RSI(2)",
                      "Lab 5 IBS reversion", "Lab 6 Bollinger fade", "Lab 7 Squeeze", "Lab 8 Opening range", "Lab 9 London breakout",
                      "Lab 10 Turn of the month", "Lab 11 Fib pullback", "Lab 12 Supertrend", "Lab 13 Inside bar",
                      "Lab 14 MACD + EMA200", "Lab 15 NR7 breakout", "Lab 16 Random baseline"};
      return lab[(int)(m - 77000)];
   }
   return "";
}

// The closing deal of a stop or target can carry magic 0, so a trade is credited
// to the bot that opened it, found through the position it belongs to.
long MagicForDeal(ulong ticket)
{
   long pid = HistoryDealGetInteger(ticket, DEAL_POSITION_ID);
   int n = ArraySize(g_posId);
   for(int i = n - 1; i >= 0; i--)
      if(g_posId[i] == pid) return g_posMagic[i];
   return HistoryDealGetInteger(ticket, DEAL_MAGIC);
}

void LoadNames()
{
   if(StringLen(BotNames) == 0) return;
   string parts[];
   int n = StringSplit(BotNames, StringGetCharacter(";", 0), parts);
   for(int i = 0; i < n; i++)
   {
      int eq = StringFind(parts[i], "=");
      if(eq <= 0) continue;
      string k = StringSubstr(parts[i], 0, eq);
      string v = StringSubstr(parts[i], eq + 1);
      StringTrimLeft(k); StringTrimRight(k);
      StringTrimLeft(v); StringTrimRight(v);
      if(StringLen(k) == 0 || StringLen(v) == 0) continue;
      int idx = BotIndex(StringToInteger(k));
      g_bots[idx].name = v;
   }
}

//+------------------------------------------------------------------+
//| Daily rule checks for the Telegram report: for each listed       |
//| market, the last finished daily candle against its 200-day       |
//| average, with IBS and RSI(2). Reading only; nothing here trades. |
//+------------------------------------------------------------------+
string Signals()
{
   string list = JAB_SIGNAL_SYMBOLS;
   if(StringLen(list) == 0) return "";
   if(g_signalsAt != 0 && TimeLocal() - g_signalsAt < (StringLen(g_signals) > 0 ? 900 : 60)) return g_signals;
   string syms[];
   int n = StringSplit(list, ',', syms);
   string rows = "";
   for(int i = 0; i < n && i < 40; i++)
   {
      string s = syms[i];
      StringTrimLeft(s);
      StringTrimRight(s);
      if(StringLen(s) == 0 || !SymbolSelect(s, true)) continue;
      MqlRates r[];
      ArraySetAsSeries(r, false);
      int got = CopyRates(s, PERIOD_D1, 1, 260, r);   // finished days only, oldest first
      while(got > 0)                                  // a short weekend candle is not a trading day
      {
         MqlDateTime d;
         TimeToStruct(r[got - 1].time, d);
         if(d.day_of_week == 0 || d.day_of_week == 6) got--; else break;
      }
      if(got < 205) continue;
      double sum = 0;
      for(int k = got - 200; k < got; k++) sum += r[k].close;
      double ma = sum / 200.0;
      double au = 0, ad = 0;
      for(int k = 1; k < got; k++)
      {
         double ch = r[k].close - r[k - 1].close;
         double u = MathMax(ch, 0), dn = MathMax(-ch, 0);
         if(k <= 2) { au += u / 2; ad += dn / 2; }
         else       { au = (au + u) / 2; ad = (ad + dn) / 2; }
      }
      double rsi = (ad == 0) ? 100 : 100 - 100 / (1 + au / ad);
      double rng = r[got - 1].high - r[got - 1].low;
      double ibs = rng > 0 ? (r[got - 1].close - r[got - 1].low) / rng : 0.5;
      int dg = (int)SymbolInfoInteger(s, SYMBOL_DIGITS);
      if(StringLen(rows) > 0) rows += ",";
      rows += "{\"s\":\"" + Esc(s) + "\",\"d\":\"" + TimeToString(r[got - 1].time, TIME_DATE) + "\",\"c\":" + Num(r[got - 1].close, dg) +
              ",\"ma\":" + Num(ma, dg) + ",\"ibs\":" + Num(ibs, 3) + ",\"rsi\":" + Num(rsi, 1) + "}";
   }
   g_signals = rows;
   g_signalsAt = TimeLocal();
   return rows;
}

//+------------------------------------------------------------------+
void Push()
{
   g_lastPush = TimeLocal();
   datetime now = TimeCurrent();
   MqlDateTime dt;
   TimeToStruct(now, dt);
   datetime dayStart  = now - (dt.hour * 3600 + dt.min * 60 + dt.sec);
   datetime weekStart = dayStart - ((dt.day_of_week + 6) % 7) * 86400;   // Monday 00:00, server time
   datetime from      = (datetime)((long)now - (long)MathMax(7, HistoryDays) * 86400);

   ArrayResize(g_bots, 0);
   ArrayResize(g_posId, 0);
   ArrayResize(g_posMagic, 0);
   LoadNames();

   bool algoOn = (bool)TerminalInfoInteger(TERMINAL_TRADE_ALLOWED) && (bool)AccountInfoInteger(ACCOUNT_TRADE_EXPERT);

   //--- closed trades
   double dayClosed = 0, weekClosed = 0, runAll = 0;
   double eq[];
   string recent[];
   ArrayResize(eq, 1);
   eq[0] = 0;

   if(HistorySelect(from, now + 60))
   {
      int total = HistoryDealsTotal();

      // pass 1: which bot opened each position
      for(int i = 0; i < total; i++)
      {
         ulong t = HistoryDealGetTicket(i);
         if(t == 0) continue;
         long type = HistoryDealGetInteger(t, DEAL_TYPE);
         if(type != DEAL_TYPE_BUY && type != DEAL_TYPE_SELL) continue;
         long entry = HistoryDealGetInteger(t, DEAL_ENTRY);
         if(entry != DEAL_ENTRY_IN && entry != DEAL_ENTRY_INOUT) continue;
         int n = ArraySize(g_posId);
         ArrayResize(g_posId, n + 1);
         ArrayResize(g_posMagic, n + 1);
         g_posId[n]    = HistoryDealGetInteger(t, DEAL_POSITION_ID);
         g_posMagic[n] = HistoryDealGetInteger(t, DEAL_MAGIC);
      }

      // pass 2: results
      for(int i = 0; i < total; i++)
      {
         ulong t = HistoryDealGetTicket(i);
         if(t == 0) continue;
         long type = HistoryDealGetInteger(t, DEAL_TYPE);
         if(type != DEAL_TYPE_BUY && type != DEAL_TYPE_SELL) continue;   // skip deposits, credits and the like

         double net = HistoryDealGetDouble(t, DEAL_PROFIT) + HistoryDealGetDouble(t, DEAL_SWAP)
                    + HistoryDealGetDouble(t, DEAL_COMMISSION) + HistoryDealGetDouble(t, DEAL_FEE);
         datetime when = (datetime)HistoryDealGetInteger(t, DEAL_TIME);
         long entry = HistoryDealGetInteger(t, DEAL_ENTRY);
         string sym = HistoryDealGetString(t, DEAL_SYMBOL);
         long magic = MagicForDeal(t);
         int b = BotIndex(magic);

         g_bots[b].run += net;
         runAll += net;
         if(when >= weekStart) { g_bots[b].week += net; weekClosed += net; }
         if(when >= dayStart)  { g_bots[b].day  += net; dayClosed  += net; }

         if(entry == DEAL_ENTRY_IN) continue;   // only a close counts as a finished trade

         g_bots[b].trades++;
         if(net > 0) g_bots[b].wins++;
         g_bots[b].symbol = sym;
         int cn = ArraySize(g_bots[b].curve);
         ArrayResize(g_bots[b].curve, cn + 1);
         g_bots[b].curve[cn] = g_bots[b].run;

         int en = ArraySize(eq);
         ArrayResize(eq, en + 1);
         eq[en] = runAll;

         // a position that was bought is closed by a sell, so report the side of the trade, not of the closing deal
         string side = (type == DEAL_TYPE_SELL) ? "buy" : "sell";
         int rn = ArraySize(recent);
         ArrayResize(recent, rn + 1);
         recent[rn] = "{\"t\":" + IntegerToString((long)when) + ",\"bot\":\"" + IntegerToString(magic) +
                      "\",\"symbol\":\"" + Esc(sym) + "\",\"side\":\"" + side +
                      "\",\"volume\":" + Num(HistoryDealGetDouble(t, DEAL_VOLUME), 2) +
                      ",\"price\":" + Num(HistoryDealGetDouble(t, DEAL_PRICE), (int)SymbolInfoInteger(sym, SYMBOL_DIGITS)) +
                      ",\"profit\":" + Num(net) + "}";
      }
   }

   //--- open trades
   double floating = 0;
   string pos = "";
   int ptotal = PositionsTotal();
   for(int i = 0; i < ptotal; i++)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      string sym = PositionGetString(POSITION_SYMBOL);
      int dg = (int)SymbolInfoInteger(sym, SYMBOL_DIGITS);
      long magic = PositionGetInteger(POSITION_MAGIC);
      double p = PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP);
      floating += p;
      int b = BotIndex(magic);
      g_bots[b].open++;
      if(StringLen(g_bots[b].symbol) == 0) g_bots[b].symbol = sym;
      string side = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY) ? "buy" : "sell";
      if(StringLen(pos) > 0) pos += ",";
      pos += "{\"ticket\":\"" + IntegerToString((long)ticket) + "\",\"bot\":\"" + IntegerToString(magic) + "\",\"symbol\":\"" + Esc(sym) + "\",\"side\":\"" + side +
             "\",\"volume\":" + Num(PositionGetDouble(POSITION_VOLUME), 2) +
             ",\"entry\":" + Num(PositionGetDouble(POSITION_PRICE_OPEN), dg) +
             ",\"sl\":" + Num(PositionGetDouble(POSITION_SL), dg) +
             ",\"tp\":" + Num(PositionGetDouble(POSITION_TP), dg) +
             ",\"price\":" + Num(PositionGetDouble(POSITION_PRICE_CURRENT), dg) +
             ",\"profit\":" + Num(p) +
             ",\"opened\":" + IntegerToString((long)PositionGetInteger(POSITION_TIME)) +
             ",\"digits\":" + IntegerToString(dg) + "}";
   }

   //--- bots
   string bots = "";
   int bn = ArraySize(g_bots);
   for(int i = 0; i < bn; i++)
   {
      // manual trades only appear when there are some
      if(g_bots[i].magic == 0 && g_bots[i].trades == 0 && g_bots[i].open == 0) continue;
      string name = g_bots[i].name;
      if(StringLen(name) == 0) name = KnownName(g_bots[i].magic);
      if(StringLen(name) == 0) name = (g_bots[i].magic == 0) ? "Manual trades" : "Bot " + IntegerToString(g_bots[i].magic);
      string state = !algoOn ? "off" : (g_bots[i].open > 0 ? "working" : "idle");
      if(g_bots[i].magic == 0) state = (g_bots[i].open > 0) ? "working" : "idle";

      string curve = "";
      int cn = ArraySize(g_bots[i].curve);
      for(int k = MathMax(0, cn - 60); k < cn; k++)
      {
         if(StringLen(curve) > 0) curve += ",";
         curve += Num(g_bots[i].curve[k]);
      }
      if(StringLen(bots) > 0) bots += ",";
      bots += "{\"id\":\"" + IntegerToString(g_bots[i].magic) + "\",\"name\":\"" + Esc(name) +
              "\",\"symbol\":\"" + Esc(g_bots[i].symbol) + "\",\"state\":\"" + state +
              "\",\"dayPL\":" + Num(g_bots[i].day) + ",\"weekPL\":" + Num(g_bots[i].week) +
              ",\"trades\":" + IntegerToString(g_bots[i].trades) + ",\"wins\":" + IntegerToString(g_bots[i].wins) +
              ",\"open\":" + IntegerToString(g_bots[i].open) + ",\"curve\":[" + curve + "]}";
   }

   //--- last closed trades, newest first
   string deals = "";
   int rn = ArraySize(recent);
   for(int i = rn - 1; i >= MathMax(0, rn - 30); i--)
   {
      if(StringLen(deals) > 0) deals += ",";
      deals += recent[i];
   }

   //--- result curve for the whole account
   string eqs = "";
   int en = ArraySize(eq);
   for(int i = MathMax(0, en - 200); i < en; i++)
   {
      if(StringLen(eqs) > 0) eqs += ",";
      eqs += Num(eq[i]);
   }

   //--- this chart's candles
   string chart = "";
   int want = MathMin(160, ChartBars);
   if(want > 0)
   {
      MqlRates rates[];
      ArraySetAsSeries(rates, false);
      int got = CopyRates(_Symbol, _Period, 0, want, rates);
      if(got > 0)
      {
         string rows = "";
         for(int i = 0; i < got; i++)
         {
            if(i > 0) rows += ",";
            rows += "[" + IntegerToString((long)rates[i].time) + "," + Num(rates[i].open, _Digits) + "," +
                    Num(rates[i].high, _Digits) + "," + Num(rates[i].low, _Digits) + "," + Num(rates[i].close, _Digits) + "]";
         }
         string tf = EnumToString((ENUM_TIMEFRAMES)_Period);
         StringReplace(tf, "PERIOD_", "");
         chart = ",\"chart\":{\"symbol\":\"" + Esc(_Symbol) + "\",\"tf\":\"" + tf + "\",\"digits\":" +
                 IntegerToString(_Digits) + ",\"bars\":[" + rows + "]}";
      }
   }

   //--- which Expert Advisors are loaded on which charts right now
   string eas = "";
   long cid = ChartFirst();
   int guard = 0;
   while(cid >= 0 && guard < 100)
   {
      string en = ChartGetString(cid, CHART_EXPERT_NAME);
      if(StringLen(en) > 0 && en != MQLInfoString(MQL_PROGRAM_NAME))
      {
         string etf = EnumToString(ChartPeriod(cid));
         StringReplace(etf, "PERIOD_", "");
         if(StringLen(eas) > 0) eas += ",";
         eas += "{\"name\":\"" + Esc(en) + "\",\"symbol\":\"" + Esc(ChartSymbol(cid)) + "\",\"tf\":\"" + etf + "\"}";
      }
      cid = ChartNext(cid);
      guard++;
   }

   //--- account
   string login  = IntegerToString(AccountInfoInteger(ACCOUNT_LOGIN));
   string masked = "***" + StringSubstr(login, MathMax(0, StringLen(login) - 3));

   string payload = "{\"v\":1,\"account\":{";
   payload += "\"name\":\"" + masked + "\",";
   payload += "\"server\":\"" + Esc(AccountInfoString(ACCOUNT_SERVER)) + "\",";
   payload += "\"currency\":\"" + Esc(AccountInfoString(ACCOUNT_CURRENCY)) + "\",";
   payload += "\"balance\":" + Num(AccountInfoDouble(ACCOUNT_BALANCE)) + ",";
   payload += "\"equity\":" + Num(AccountInfoDouble(ACCOUNT_EQUITY)) + ",";
   payload += "\"dayPL\":" + Num(dayClosed + floating) + ",";
   payload += "\"weekPL\":" + Num(weekClosed + floating) + ",";
   payload += "\"floating\":" + Num(floating) + ",";
   payload += "\"algo\":" + (algoOn ? "true" : "false") + "},";
   payload += "\"bots\":[" + bots + "],";
   payload += "\"positions\":[" + pos + "],";
   payload += "\"deals\":[" + deals + "],";
   payload += "\"equity\":[" + eqs + "],";
   payload += "\"eas\":[" + eas + "],";
   string cantWhy = "";
   payload += "\"control\":{\"allowed\":" + (AllowControl ? "true" : "false") +
              ",\"paused\":" + (IsPaused() ? "true" : "false") +
              ",\"ready\":" + ((AllowControl && CanTrade(cantWhy)) ? "true" : "false") +
              ",\"open\":" + ((AllowControl && AllowOpen) ? "true" : "false") +
              ",\"demo\":" + ((AccountInfoInteger(ACCOUNT_TRADE_MODE) != ACCOUNT_TRADE_MODE_REAL) ? "true" : "false") +
              ",\"live\":" + (AllowLiveOrders ? "true" : "false") +
              ",\"why\":\"" + Esc(cantWhy) + "\"}";
   // Last prices of the Market Watch list, so an order form in JAB can show where the market is.
   string quotes = "";
   int shown = 0;
   for(int qi = 0; qi < SymbolsTotal(true) && shown < 60; qi++)
   {
      string qs = SymbolName(qi, true);
      MqlTick qt;
      if(!SymbolInfoTick(qs, qt) || qt.bid <= 0 || qt.ask <= 0) continue;
      int qd = (int)SymbolInfoInteger(qs, SYMBOL_DIGITS);
      if(shown > 0) quotes += ",";
      quotes += "{\"s\":\"" + Esc(qs) + "\",\"b\":" + DoubleToString(qt.bid, qd) + ",\"a\":" + DoubleToString(qt.ask, qd) + ",\"d\":" + IntegerToString(qd) + "}";
      shown++;
   }
   payload += ",\"quotes\":[" + quotes + "]";
   string sig = Signals();
   if(StringLen(sig) > 0) payload += ",\"signals\":{\"rows\":[" + sig + "]}";
   payload += chart;
   payload += "}";

   string body = "{\"p_feed\":\"" + Esc(FeedId) + "\",\"p_wkey\":\"" + Esc(WriteKey) +
                 "\",\"p_channel\":\"mt5\",\"p_payload\":" + payload + "}";

   char data[], result[];
   string resultHeaders;
   int len = StringToCharArray(body, data, 0, WHOLE_ARRAY, CP_UTF8);
   if(len > 0) ArrayResize(data, len - 1);   // drop the trailing NUL
   string url = TrimUrl(RelayUrl) + "/rest/v1/rpc/jab_feed_write";
   string headers = "Content-Type: application/json\r\napikey: " + RelayKey +
                    "\r\nAuthorization: Bearer " + RelayKey + "\r\n";

   ResetLastError();
   int code = WebRequest("POST", url, headers, 8000, data, result, resultHeaders);
   if(code == g_lastCode) return;             // say it once, not every minute
   g_lastCode = code;
   if(code == -1)
      Print("JABReporter: could not send (error ", GetLastError(), "). Add ", TrimUrl(RelayUrl),
            " under Tools > Options > Expert Advisors > Allow WebRequest for listed URL.");
   else if(code < 200 || code >= 300)
      Print("JABReporter: the relay replied ", code, " ", CharArrayToString(result, 0, WHOLE_ARRAY, CP_UTF8));
   else
      Print("JABReporter: reporting to JAB.");
}

//+------------------------------------------------------------------+
//| Trade controls. Only reached with AllowControl on.               |
//| Closing, pausing and resuming, and (with AllowOpen) OpenOrder,   |
//| the one place in this file that can open a trade.                |
//+------------------------------------------------------------------+
bool IsPaused() { return GlobalVariableCheck(JAB_PAUSE_FLAG); }

bool CanTrade(string &why)
{
   why = "";
   if(!(bool)TerminalInfoInteger(TERMINAL_TRADE_ALLOWED))
      why = "Algo Trading is switched off in MT5, so the reporter cannot close trades.";
   else if(!(bool)MQLInfoInteger(MQL_TRADE_ALLOWED))
      why = "The reporter is not allowed to trade: tick Allow Algo Trading on its Common tab.";
   else if(!(bool)AccountInfoInteger(ACCOUNT_TRADE_EXPERT) || !(bool)AccountInfoInteger(ACCOUNT_TRADE_ALLOWED))
      why = "The broker does not allow trading on this account right now.";
   return(StringLen(why) == 0);
}

int Rpc(string fn, string body, string &reply)
{
   char data[], result[];
   string resultHeaders;
   int len = StringToCharArray(body, data, 0, WHOLE_ARRAY, CP_UTF8);
   if(len > 0) ArrayResize(data, len - 1);
   string headers = "Content-Type: application/json\r\napikey: " + RelayKey +
                    "\r\nAuthorization: Bearer " + RelayKey + "\r\n";
   ResetLastError();
   int code = WebRequest("POST", TrimUrl(RelayUrl) + "/rest/v1/rpc/" + fn, headers, 8000, data, result, resultHeaders);
   reply = (ArraySize(result) > 0) ? CharArrayToString(result, 0, WHOLE_ARRAY, CP_UTF8) : "";
   return code;
}

bool CloseTicket(ulong ticket, string &note)
{
   if(!PositionSelectByTicket(ticket))
   {
      note = "No open trade with that ticket. It may already be closed.";
      return false;
   }
   string sym  = PositionGetString(POSITION_SYMBOL);
   string side = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY) ? "buy" : "sell";
   string what = side + " " + DoubleToString(PositionGetDouble(POSITION_VOLUME), 2) + " " + sym;
   int dg = (int)SymbolInfoInteger(sym, SYMBOL_DIGITS);
   g_trade.SetTypeFillingBySymbol(sym);
   bool sent = g_trade.PositionClose(ticket);
   uint rc = g_trade.ResultRetcode();
   if(sent && (rc == TRADE_RETCODE_DONE || rc == TRADE_RETCODE_DONE_PARTIAL || rc == TRADE_RETCODE_PLACED))
   {
      note = "Closed " + what + " at " + DoubleToString(g_trade.ResultPrice(), dg) + ".";
      Print("JABReporter: ", note, " (asked for from JAB)");
      return true;
   }
   note = "MT5 would not close " + what + ": " + g_trade.ResultRetcodeDescription() + " (" + IntegerToString((int)rc) + ").";
   Print("JABReporter: ", note);
   return false;
}

bool Flatten(string &note)
{
   // Pause first, so the guard below catches anything a bot opens while the closing is under way.
   GlobalVariableSet(JAB_PAUSE_FLAG, (double)TimeCurrent());
   string why;
   if(!CanTrade(why))
   {
      note = "Bots paused, but nothing was closed. " + why;
      return false;
   }
   int closed = 0, deleted = 0, failed = 0;
   string firstFail = "";
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong t = PositionGetTicket(i);
      if(t == 0) continue;
      string n;
      if(CloseTicket(t, n)) closed++;
      else { failed++; if(StringLen(firstFail) == 0) firstFail = n; }
   }
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      ulong t = OrderGetTicket(i);
      if(t == 0) continue;
      if(g_trade.OrderDelete(t)) deleted++;
      else { failed++; if(StringLen(firstFail) == 0) firstFail = "A pending order could not be deleted: " + g_trade.ResultRetcodeDescription() + "."; }
   }
   note = "Closed " + IntegerToString(closed) + (closed == 1 ? " trade" : " trades") + ", deleted " +
          IntegerToString(deleted) + (deleted == 1 ? " pending order" : " pending orders") + ". Bots paused.";
   if(failed > 0) note += " " + IntegerToString(failed) + " could not be dealt with. " + firstFail;
   Print("JABReporter: ", note, " (asked for from JAB)");
   return(failed == 0);
}

// While paused: close whatever a bot opens and delete whatever a bot queues. Trades placed by hand
// (magic number 0) are left alone, so the account can still be traded manually during a pause.
void Guard()
{
   string why;
   if(!CanTrade(why)) return;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong t = PositionGetTicket(i);
      if(t == 0 || PositionGetInteger(POSITION_MAGIC) == 0) continue;
      string n;
      CloseTicket(t, n);
      if(n != g_lastGuard) { g_lastGuard = n; Print("JABReporter: paused, so a bot's new trade was closed. ", n); }
   }
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      ulong t = OrderGetTicket(i);
      if(t == 0 || OrderGetInteger(ORDER_MAGIC) == 0) continue;
      g_trade.OrderDelete(t);
   }
}

// Opens ONE trade at the market, sent from JAB. The size comes from the money at risk and the distance to the stop.
// Refuses without a stop, on a real-money account unless AllowLiveOrders is on, while the bots are paused,
// and whenever the limits that came with the order (largest size, most open trades) would be broken.
bool OpenOrder(string sym, string side, double risk, double sl, double tp, double maxLots, int maxOpen, string &note)
{
   string why;
   string cur = AccountInfoString(ACCOUNT_CURRENCY);
   if(!AllowOpen) { note = "Opening trades is switched off on the reporter (AllowOpen)."; return false; }
   if(!CanTrade(why)) { note = why; return false; }
   if(IsPaused()) { note = "Bots are paused from JAB. Resume them before opening a trade."; return false; }
   if(AccountInfoInteger(ACCOUNT_TRADE_MODE) == ACCOUNT_TRADE_MODE_REAL && !AllowLiveOrders)
   { note = "This is a real-money account. Opening from JAB is for demo accounts until AllowLiveOrders is set to true on the reporter."; return false; }
   if(side != "buy" && side != "sell") { note = "An order has to be a buy or a sell."; return false; }
   if(risk <= 0 || sl <= 0) { note = "An order needs money at risk and a stop."; return false; }
   if(!SymbolSelect(sym, true)) { note = "MT5 has no market called " + sym + "."; return false; }
   if(maxOpen > 0 && PositionsTotal() >= maxOpen)
   { note = "There are already " + IntegerToString(PositionsTotal()) + " open trades and your limit is " + IntegerToString(maxOpen) + "."; return false; }

   MqlTick tk;
   if(!SymbolInfoTick(sym, tk) || tk.ask <= 0 || tk.bid <= 0) { note = "No live price for " + sym + " right now. The market may be closed."; return false; }
   bool buy = (side == "buy");
   int dg = (int)SymbolInfoInteger(sym, SYMBOL_DIGITS);
   double pt = SymbolInfoDouble(sym, SYMBOL_POINT);
   double px = buy ? tk.ask : tk.bid;
   sl = NormalizeDouble(sl, dg);
   tp = (tp > 0) ? NormalizeDouble(tp, dg) : 0;
   if((buy && sl >= tk.bid) || (!buy && sl <= tk.ask))
   { note = "The stop " + DoubleToString(sl, dg) + " is on the wrong side of the price, now " + DoubleToString(px, dg) + ". Nothing was placed."; return false; }
   if(tp > 0 && ((buy && tp <= tk.ask) || (!buy && tp >= tk.bid)))
   { note = "The target " + DoubleToString(tp, dg) + " is on the wrong side of the price, now " + DoubleToString(px, dg) + ". Nothing was placed."; return false; }
   double minDist = (double)SymbolInfoInteger(sym, SYMBOL_TRADE_STOPS_LEVEL) * pt;
   if(MathAbs(px - sl) < minDist || MathAbs(px - sl) < pt)
   { note = "The stop is closer to the price than " + sym + " allows. Nothing was placed."; return false; }

   double pl = 0;
   if(!OrderCalcProfit(buy ? ORDER_TYPE_BUY : ORDER_TYPE_SELL, sym, 1.0, px, sl, pl) || pl >= 0)
   { note = "MT5 could not work out a size for " + sym + ". Nothing was placed."; return false; }
   double lossPerLot = -pl;
   double step = SymbolInfoDouble(sym, SYMBOL_VOLUME_STEP);
   double vmin = SymbolInfoDouble(sym, SYMBOL_VOLUME_MIN);
   double vmax = SymbolInfoDouble(sym, SYMBOL_VOLUME_MAX);
   if(step <= 0) step = vmin > 0 ? vmin : 0.01;
   int vd = (int)MathMax(0, MathCeil(-MathLog10(step) - 1e-9));
   double lots = MathFloor(risk / lossPerLot / step + 1e-9) * step;
   bool capped = false;
   if(maxLots > 0 && lots > maxLots) { lots = MathFloor(maxLots / step + 1e-9) * step; capped = true; }
   if(vmax > 0 && lots > vmax) { lots = vmax; capped = true; }
   lots = NormalizeDouble(lots, vd);
   if(lots < vmin || lots <= 0)
   {
      note = cur + " " + DoubleToString(risk, 2) + " at risk is too small for " + sym + " with that stop: the smallest size, " +
             DoubleToString(vmin, vd) + ", would risk " + cur + " " + DoubleToString(vmin * lossPerLot, 2) + ". Nothing was placed.";
      return false;
   }
   double margin = 0;
   if(OrderCalcMargin(buy ? ORDER_TYPE_BUY : ORDER_TYPE_SELL, sym, lots, px, margin) && margin > AccountInfoDouble(ACCOUNT_MARGIN_FREE))
   { note = "Not enough free margin for " + DoubleToString(lots, vd) + " " + sym + ". Nothing was placed."; return false; }

   g_trade.SetExpertMagicNumber(JAB_ORDER_MAGIC);
   g_trade.SetTypeFillingBySymbol(sym);
   bool sent = buy ? g_trade.Buy(lots, sym, 0, sl, tp, "JAB") : g_trade.Sell(lots, sym, 0, sl, tp, "JAB");
   uint rc = g_trade.ResultRetcode();
   g_trade.SetExpertMagicNumber(0);
   if(sent && (rc == TRADE_RETCODE_DONE || rc == TRADE_RETCODE_DONE_PARTIAL || rc == TRADE_RETCODE_PLACED))
   {
      double fill = g_trade.ResultPrice() > 0 ? g_trade.ResultPrice() : px;
      double vol  = g_trade.ResultVolume() > 0 ? g_trade.ResultVolume() : lots;
      note = (buy ? "Bought " : "Sold ") + DoubleToString(vol, vd) + " " + sym + " at " + DoubleToString(fill, dg) +
             ", stop " + DoubleToString(sl, dg) + (tp > 0 ? ", target " + DoubleToString(tp, dg) : "") +
             ", risking about " + cur + " " + DoubleToString(vol * lossPerLot, 2) + "." + (capped ? " Size held down by your limit." : "");
      Print("JABReporter: ", note, " (asked for from JAB)");
      return true;
   }
   note = "MT5 would not place the " + side + " on " + sym + ": " + g_trade.ResultRetcodeDescription() + " (" + IntegerToString((int)rc) + ").";
   Print("JABReporter: ", note);
   return false;
}

void Control()
{
   if(IsPaused()) Guard();

   string reply;
   int code = Rpc("jab_cmd_take", "{\"p_feed\":\"" + Esc(FeedId) + "\",\"p_wkey\":\"" + Esc(WriteKey) + "\"}", reply);
   if(code != 200)
   {
      if(code != g_lastCtlCode)
         Print("JABReporter: could not check for commands (", code, "). ", StringSubstr(reply, 0, 160));
      g_lastCtlCode = code;
      return;
   }
   // The relay answers with one quoted line: "id|kind|ticket;id|kind|ticket", "" for nothing, "!off" when controls are off in JAB.
   string line = reply;
   StringReplace(line, "\"", "");
   StringTrimLeft(line); StringTrimRight(line);
   if(line == "!off")
   {
      if(g_lastCtlCode != -200) Print("JABReporter: AllowControl is on here, but trade controls are switched off in JAB.");
      g_lastCtlCode = -200;
      return;
   }
   g_lastCtlCode = 200;
   if(StringLen(line) == 0) return;

   string cmds[];
   int n = StringSplit(line, ';', cmds);
   for(int i = 0; i < n; i++)
   {
      string f[];
      if(StringSplit(cmds[i], '|', f) < 3) continue;
      long id = StringToInteger(f[0]);
      string kind = f[1];
      ulong ticket = (ulong)StringToInteger(f[2]);
      bool ok = false;
      string note = "";
      if(kind == "close")
      {
         string why;
         if(!CanTrade(why)) note = why;
         else ok = CloseTicket(ticket, note);
      }
      else if(kind == "flatten") ok = Flatten(note);
      else if(kind == "open")
      {
         // id|open|0|symbol|side|risk|stop|target|maxLots|maxOpen
         if(ArraySize(f) < 10) note = "The order arrived incomplete, so nothing was placed.";
         else ok = OpenOrder(f[3], f[4], StringToDouble(f[5]), StringToDouble(f[6]), StringToDouble(f[7]),
                             StringToDouble(f[8]), (int)StringToInteger(f[9]), note);
      }
      else if(kind == "resume")
      {
         GlobalVariableDel(JAB_PAUSE_FLAG);
         ok = true; note = "Pause lifted. Bots can trade again.";
         Print("JABReporter: ", note, " (asked for from JAB)");
      }
      else note = "The reporter does not know that command.";

      string ignore;
      Rpc("jab_cmd_done", "{\"p_feed\":\"" + Esc(FeedId) + "\",\"p_wkey\":\"" + Esc(WriteKey) + "\",\"p_id\":" + IntegerToString(id) +
          ",\"p_ok\":" + (ok ? "true" : "false") + ",\"p_note\":\"" + Esc(note) + "\"}", ignore);
   }
   Push();   // show the new state straight away
}

//+------------------------------------------------------------------+
//| Price history for the backtests. Read-only: it copies closed     |
//| daily candles of the symbols named in JABReporterOptions.mqh to  |
//| MQL5\Files\JAB\<symbol>_D1.csv, once each time the reporter      |
//| starts. Nothing is sent anywhere.                                |
//+------------------------------------------------------------------+
void ExportHistory()
{
   string list = JAB_EXPORT_SYMBOLS;
   if(StringLen(list) == 0) { g_exportDone = true; return; }
   g_exportTries++;
   string syms[];
   int n = StringSplit(list, ',', syms);
   bool all = true;
   string spreads = "symbol,spread,point,digits\n";
   FolderCreate("JAB");
   for(int k = 0; k < n; k++)
   {
      string s = syms[k];
      StringTrimLeft(s); StringTrimRight(s);
      if(StringLen(s) == 0) continue;
      if(!SymbolSelect(s, true)) { if(g_exportTries == 1) Print("JABReporter: history export: no symbol called ", s); continue; }
      int dg = (int)SymbolInfoInteger(s, SYMBOL_DIGITS);
      double pt = SymbolInfoDouble(s, SYMBOL_POINT);
      spreads += s + "," + DoubleToString(SymbolInfoInteger(s, SYMBOL_SPREAD) * pt, dg) + "," + DoubleToString(pt, dg) + "," + IntegerToString(dg) + "\n";
      MqlRates r[];
      int got = CopyRates(s, PERIOD_D1, 1, JAB_EXPORT_BARS, r);   // from bar 1: closed candles only
      if(got < 250) { all = false; continue; }                   // the terminal is still downloading this history
      int h = FileOpen("JAB\\" + s + "_D1.csv", FILE_WRITE | FILE_TXT | FILE_ANSI);
      if(h == INVALID_HANDLE) { all = false; continue; }          // busy (a second reporter may be writing it): try again next time
      FileWriteString(h, "time,open,high,low,close,volume\n");
      for(int i = 0; i < got; i++)
      {
         MqlDateTime t;
         TimeToStruct(r[i].time, t);
         FileWriteString(h, StringFormat("%04d-%02d-%02dT12:00:00Z,", t.year, t.mon, t.day) +
                            DoubleToString(r[i].open, dg) + "," + DoubleToString(r[i].high, dg) + "," +
                            DoubleToString(r[i].low, dg) + "," + DoubleToString(r[i].close, dg) + "," +
                            IntegerToString(r[i].tick_volume) + "\n");
      }
      FileClose(h);
      Print("JABReporter: exported ", got, " daily candles of ", s, " to MQL5\\Files\\JAB\\", s, "_D1.csv");
   }
   int hs = FileOpen("JAB\\spreads.csv", FILE_WRITE | FILE_TXT | FILE_ANSI);
   if(hs != INVALID_HANDLE) { FileWriteString(hs, spreads); FileClose(hs); }
   if(all || g_exportTries >= 12) g_exportDone = true;
}
//+------------------------------------------------------------------+
