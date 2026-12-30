-- JAB relay: weekday report to Telegram
-- Run once in the Supabase SQL editor, after relay.sql.
-- Each feed can link its own Telegram bot. The relay then sends that feed's summary every weekday at the hour chosen.
-- Nothing here can trade. The bot token is stored where only these functions can read it.

-- pg_net lets the database call Telegram. runner.sql turns it on too; this is here so the file also works on its own.
do $$ begin create extension if not exists pg_net; exception when others then raise notice 'pg_net could not be turned on here (%)', sqlerrm; end $$;

create table if not exists public.jab_telegram (
  feed      text primary key references public.jab_feeds(feed) on delete cascade,
  token     text not null,
  chat_id   text,
  code      text,
  link_req  bigint,
  hour      int  not null default 7,
  tz        text not null default 'Europe/London',
  enabled   boolean not null default false,
  last_sent date,
  last_req  bigint,
  last_at   timestamptz
);
alter table public.jab_telegram enable row level security;
revoke all on public.jab_telegram from anon, authenticated;

create or replace function public.jab_tg_auth(p_feed text, p_wkey text) returns void
language plpgsql security definer set search_path = public
as $$
begin
  if p_wkey is null or not exists (select 1 from public.jab_feeds where feed = p_feed and whash = public.jab_hash(p_wkey)) then
    raise exception 'unknown feed or wrong write key';
  end if;
end $$;

create or replace function public.jab_tg_esc(t text) returns text
language sql immutable
as $$ select replace(replace(replace(coalesce(t, ''), '&', '&amp;'), '<', '&lt;'), '>', '&gt;') $$;

create or replace function public.jab_tg_pl(v numeric) returns text
language sql immutable
as $$ select case when v > 0 then '+' when v < 0 then '-' else '' end || trim(to_char(abs(coalesce(v, 0)), '999G999G990D00')) $$;

-- The text of one feed's report, built from the latest report MT5 sent.
create or replace function public.jab_tg_compose(p_feed text) returns text
language plpgsql security definer set search_path = public
as $$
declare
  d record; p jsonb; a jsonb; r jsonb; cur text; msg text; nl text := E'\n';
  zone text; mins int; n int; names jsonb := '{}'::jsonb; ibs text := ''; rsi text := ''; sd text := '';
begin
  select coalesce((select tz from public.jab_telegram where feed = p_feed), 'Europe/London') into zone;
  msg := '<b>JAB daily report</b>, ' || to_char(now() at time zone zone, 'Dy DD Mon');
  select at, payload into d from public.jab_feed_data where feed = p_feed and channel = 'mt5';
  if not found then
    return msg || nl || 'No report has arrived from MetaTrader 5 yet. Check the reporter is on a chart.';
  end if;
  p := d.payload; a := coalesce(p->'account', '{}'::jsonb); cur := coalesce(a->>'currency', '');
  msg := msg || nl || 'Account ' || public.jab_tg_esc(a->>'name') || ' on ' || public.jab_tg_esc(a->>'server')
      || nl || 'Equity ' || trim(to_char(coalesce((a->>'equity')::numeric, 0), '999G999G990D00')) || ' ' || public.jab_tg_esc(cur)
      || '. Today ' || public.jab_tg_pl((a->>'dayPL')::numeric) || ', this week ' || public.jab_tg_pl((a->>'weekPL')::numeric) || '.';

  mins := floor(extract(epoch from (now() - d.at)) / 60);
  if mins >= 15 then
    msg := msg || nl || 'Warning: the last report from MT5 was '
        || case when mins >= 2880 then (mins / 1440) || ' days' when mins >= 120 then (mins / 60) || ' hours' else mins || ' minutes' end
        || ' ago, so these figures are from then. MT5 or the computer may be off.';
  end if;
  if coalesce((p->'control'->>'paused')::boolean, false) then msg := msg || nl || 'Bots are paused from JAB.'; end if;
  if not coalesce((a->>'algo')::boolean, true) then msg := msg || nl || 'Algo Trading is switched off in MT5.'; end if;

  for r in select * from jsonb_array_elements(coalesce(p->'bots', '[]'::jsonb)) loop
    names := names || jsonb_build_object(r->>'id', r->>'name');
  end loop;

  n := jsonb_array_length(coalesce(p->'positions', '[]'::jsonb));
  msg := msg || nl || nl || '<b>Open trades (' || n || ')</b>';
  if n = 0 then msg := msg || nl || 'None.'; end if;
  for r in select * from jsonb_array_elements(coalesce(p->'positions', '[]'::jsonb)) limit 8 loop
    msg := msg || nl || public.jab_tg_esc(r->>'symbol') || ' ' || public.jab_tg_esc(r->>'side') || ' ' || coalesce(r->>'volume', '')
        || ', ' || public.jab_tg_pl((r->>'profit')::numeric)
        || case when coalesce((r->>'sl')::numeric, 0) = 0 then ' (no stop)' else '' end;
  end loop;
  if n > 8 then msg := msg || nl || 'and ' || (n - 8) || ' more.'; end if;

  n := jsonb_array_length(coalesce(p->'deals', '[]'::jsonb));
  if n > 0 then
    msg := msg || nl || nl || '<b>Last closed trades</b>';
    for r in select * from jsonb_array_elements(p->'deals') limit 5 loop
      msg := msg || nl || to_char(to_timestamp((r->>'t')::bigint) at time zone 'UTC', 'DD Mon') || ' ' || public.jab_tg_esc(r->>'symbol') || ' '
          || public.jab_tg_esc(r->>'side') || ', ' || public.jab_tg_pl((r->>'profit')::numeric)
          || case when names ? (r->>'bot') then ' (' || public.jab_tg_esc(names->>(r->>'bot')) || ')' else '' end;
    end loop;
  end if;

  if jsonb_typeof(p->'signals'->'rows') = 'array' and jsonb_array_length(p->'signals'->'rows') > 0 then
    for r in select * from jsonb_array_elements(p->'signals'->'rows') loop
      sd := coalesce(nullif(sd, ''), r->>'d');
      if (r->>'c')::numeric > (r->>'ma')::numeric then
        if (r->>'ibs')::numeric < 0.2 then ibs := ibs || case when ibs = '' then '' else ', ' end || public.jab_tg_esc(r->>'s') || ' (' || trim(to_char((r->>'ibs')::numeric, '0D00')) || ')'; end if;
        if (r->>'rsi')::numeric < 10 then rsi := rsi || case when rsi = '' then '' else ', ' end || public.jab_tg_esc(r->>'s') || ' (' || round((r->>'rsi')::numeric) || ')'; end if;
      end if;
    end loop;
    msg := msg || nl || nl || '<b>Setups at the last daily close</b>' || case when sd <> '' then ' (' || public.jab_tg_esc(sd) || ')' else '' end
        || nl || 'IBS reversion: ' || case when ibs = '' then 'none' else ibs end
        || nl || 'RSI(2) pullback: ' || case when rsi = '' then 'none' else rsi end
        || nl || 'Checked on ' || jsonb_array_length(p->'signals'->'rows') || ' markets: close above the 200-day average, and IBS under 0.20 or RSI(2) under 10. A rule check, not advice.';
  end if;
  return msg;
end $$;

create or replace function public.jab_tg_send(p_feed text, p_text text) returns bigint
language plpgsql security definer set search_path = public
as $$
declare t record; req bigint;
begin
  select * into t from public.jab_telegram where feed = p_feed;
  if not found or t.chat_id is null then raise exception 'Telegram is not linked for this feed'; end if;
  select net.http_post(
    url := 'https://api.telegram.org/bot' || t.token || '/sendMessage',
    body := jsonb_build_object('chat_id', t.chat_id, 'text', p_text, 'parse_mode', 'HTML', 'disable_web_page_preview', true),
    headers := '{"Content-Type":"application/json"}'::jsonb,
    timeout_milliseconds := 8000) into req;
  update public.jab_telegram set last_req = req, last_at = now() where feed = p_feed;
  return req;
end $$;

-- Save (or, with a null token, forget) the bot token. Returns the code to send to the bot.
create or replace function public.jab_tg_set(p_feed text, p_wkey text, p_token text) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare c text;
begin
  perform public.jab_tg_auth(p_feed, p_wkey);
  if p_token is null or btrim(p_token) = '' then
    delete from public.jab_telegram where feed = p_feed;
    return jsonb_build_object('ok', true, 'set', false);
  end if;
  p_token := btrim(p_token);
  if p_token !~ '^[0-9]{6,12}:[A-Za-z0-9_-]{30,60}$' then
    raise exception 'That does not look like a Telegram bot token. It is the long line BotFather gives you, like 123456789:AA...';
  end if;
  c := lpad((floor(random() * 900000) + 100000)::int::text, 6, '0');
  insert into public.jab_telegram (feed, token, code) values (p_feed, p_token, c)
  on conflict (feed) do update set token = excluded.token, code = excluded.code, chat_id = null, link_req = null, enabled = false;
  return jsonb_build_object('ok', true, 'set', true, 'code', c);
end $$;

-- Ask Telegram who has written to the bot. jab_tg_status reads the answer a moment later.
create or replace function public.jab_tg_link(p_feed text, p_wkey text) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare t record; req bigint;
begin
  perform public.jab_tg_auth(p_feed, p_wkey);
  select * into t from public.jab_telegram where feed = p_feed;
  if not found then raise exception 'Save a bot token first'; end if;
  select net.http_get(url := 'https://api.telegram.org/bot' || t.token || '/getUpdates', timeout_milliseconds := 8000) into req;
  update public.jab_telegram set link_req = req where feed = p_feed;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.jab_tg_status(p_feed text, p_wkey text) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare t record; resp record; j jsonb; u jsonb; chat text; note text := ''; ls int; le text;
begin
  perform public.jab_tg_auth(p_feed, p_wkey);
  select * into t from public.jab_telegram where feed = p_feed;
  if not found then return jsonb_build_object('set', false); end if;

  if t.chat_id is null and t.link_req is not null then
    select status_code, content, error_msg, timed_out into resp from net._http_response where id = t.link_req;
    if found then
      if resp.status_code = 200 then
        begin j := resp.content::jsonb; exception when others then j := '{}'::jsonb; end;
        for u in select * from jsonb_array_elements(coalesce(j->'result', '[]'::jsonb)) loop
          if btrim(coalesce(u->'message'->>'text', '')) = t.code then chat := u->'message'->'chat'->>'id'; end if;
        end loop;
        if chat is not null then
          update public.jab_telegram set chat_id = chat, link_req = null, enabled = true where feed = p_feed;
          perform public.jab_tg_send(p_feed, '<b>JAB is linked.</b>' || E'\n' || 'Your weekday report will arrive here. Change the time or switch it off in JAB, under Bots, Feed, Telegram report.');
          select * into t from public.jab_telegram where feed = p_feed;
        else
          note := 'Telegram has not seen the code yet. Send it to your bot as a message, then try again.';
          update public.jab_telegram set link_req = null where feed = p_feed; t.link_req := null;
        end if;
      else
        note := case when resp.status_code in (401, 404) then 'Telegram does not recognise that bot token. Copy it again from BotFather.'
                     else 'Telegram could not be reached just now. Try again in a moment.' end;
        update public.jab_telegram set link_req = null where feed = p_feed; t.link_req := null;
      end if;
    end if;
  end if;

  if t.last_req is not null then
    select status_code, left(coalesce(error_msg, ''), 120) into ls, le from net._http_response where id = t.last_req;
  end if;
  return jsonb_build_object('set', true, 'linked', t.chat_id is not null, 'code', case when t.chat_id is null then t.code end,
    'pending', t.chat_id is null and t.link_req is not null, 'note', note,
    'hour', t.hour, 'tz', t.tz, 'enabled', t.enabled, 'last_sent', t.last_sent, 'last_at', t.last_at, 'last_status', ls, 'last_error', le);
end $$;

create or replace function public.jab_tg_prefs(p_feed text, p_wkey text, p_hour int, p_tz text, p_enabled boolean) returns jsonb
language plpgsql security definer set search_path = public
as $$
begin
  perform public.jab_tg_auth(p_feed, p_wkey);
  if p_hour is null or p_hour < 0 or p_hour > 23 then raise exception 'The hour has to be between 0 and 23'; end if;
  if not exists (select 1 from pg_timezone_names where name = p_tz) then raise exception 'Unknown time zone'; end if;
  update public.jab_telegram set hour = p_hour, tz = p_tz, enabled = coalesce(p_enabled, false) and chat_id is not null where feed = p_feed;
  if not found then raise exception 'Save a bot token first'; end if;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.jab_tg_test(p_feed text, p_wkey text) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare t record;
begin
  perform public.jab_tg_auth(p_feed, p_wkey);
  select * into t from public.jab_telegram where feed = p_feed;
  if not found or t.chat_id is null then raise exception 'Link Telegram first'; end if;
  if t.last_at is not null and t.last_at > now() - interval '20 seconds' then raise exception 'One was sent a moment ago. Give it 20 seconds.'; end if;
  perform public.jab_tg_send(p_feed, public.jab_tg_compose(p_feed));
  return jsonb_build_object('ok', true);
end $$;

-- Called every ten minutes by the scheduler: sends each feed's report once, on weekdays, at its hour.
create or replace function public.jab_tg_tick() returns int
language plpgsql security definer set search_path = public
as $$
declare t record; loc timestamp; n int := 0;
begin
  for t in select * from public.jab_telegram where enabled and chat_id is not null loop
    loc := now() at time zone t.tz;
    if extract(isodow from loc) between 1 and 5 and extract(hour from loc) >= t.hour and extract(hour from loc) < t.hour + 4
       and (t.last_sent is null or t.last_sent < loc::date) then
      begin
        perform public.jab_tg_send(t.feed, public.jab_tg_compose(t.feed));
        update public.jab_telegram set last_sent = loc::date where feed = t.feed;
        n := n + 1;
      exception when others then null;   -- one feed's trouble must not stop the others
      end;
    end if;
  end loop;
  return n;
end $$;

revoke all on function public.jab_tg_auth(text, text) from public, anon, authenticated;
revoke all on function public.jab_tg_compose(text) from public, anon, authenticated;
revoke all on function public.jab_tg_send(text, text) from public, anon, authenticated;
revoke all on function public.jab_tg_tick() from public, anon, authenticated;
revoke all on function public.jab_tg_set(text, text, text) from public;
revoke all on function public.jab_tg_link(text, text) from public;
revoke all on function public.jab_tg_status(text, text) from public;
revoke all on function public.jab_tg_prefs(text, text, int, text, boolean) from public;
revoke all on function public.jab_tg_test(text, text) from public;
grant execute on function public.jab_tg_set(text, text, text) to anon, authenticated;
grant execute on function public.jab_tg_link(text, text) to anon, authenticated;
grant execute on function public.jab_tg_status(text, text) to anon, authenticated;
grant execute on function public.jab_tg_prefs(text, text, int, text, boolean) to anon, authenticated;
grant execute on function public.jab_tg_test(text, text) to anon, authenticated;

-- The scheduler. pg_cron is part of Supabase; this turns it on and books the ten-minute check.
do $$
begin
  create extension if not exists pg_cron;
  perform cron.schedule('jab-telegram', '*/10 * * * *', 'select public.jab_tg_tick()');
exception when others then
  raise notice 'pg_cron is not available here (%). The report will only send when asked for a test.', sqlerrm;
end $$;
