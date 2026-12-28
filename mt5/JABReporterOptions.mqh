//+------------------------------------------------------------------+
//| JABReporterOptions.mqh                                           |
//| Your own defaults for the JAB reporter. Updating the reporter    |
//| never changes this file.                                         |
//|                                                                  |
//| JAB_ALLOW_CONTROL                                                |
//|   true  = the reporter starts with AllowControl on, so JAB can   |
//|           close trades through it (close, close all and pause).  |
//|   false = the reporter starts read-only.                         |
//| JAB_EXPORT_SYMBOLS                                               |
//|   Symbols whose daily candles are copied to MQL5\Files\JAB\     |
//|   each time the reporter starts, for the backtests. "" = none.   |
//| JAB_EXPORT_BARS                                                  |
//|   How many daily candles to copy (3000 is about 11.5 years).     |
//| After changing anything, compile JABReporter (F7 on its tab).    |
//+------------------------------------------------------------------+
#define JAB_ALLOW_CONTROL  false
#define JAB_EXPORT_SYMBOLS ""
#define JAB_EXPORT_BARS    3000
