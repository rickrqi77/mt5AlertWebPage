//+------------------------------------------------------------------+
//|                                              GoldPriceAlert.mq5  |
//|                     XAUUSD Gold Price Alert System for MT5       |
//|  One Cloudflare request each interval: send the latest price and |
//|  which alerts are still armed, and receive the saved alerts.    |
//|  Sends Telegram directly when a price is crossed.               |
//+------------------------------------------------------------------+
#property copyright "Gold Alert System"
#property link      ""
#property version   "1.26"
#property description "XAUUSD gold price alert EA. One request sends price and alert usage, and receives saved alerts. Telegram sent by the EA. Also executes one-shot close-all commands from the watch app (close only, never opens positions)."

#include <Trade/Trade.mqh>

//--- inputs
input string InpApiBaseUrl      = "https://alertdata.pages.dev";      // Cloudflare site, no trailing slash
input string InpApiToken        = "";                                 // API Token (same as Worker secret API_TOKEN)
input string InpSymbol          = "";                                 // Empty = chart symbol
input int    InpSyncSeconds     = 3;                                  // One sync request (seconds, 3-3600). Sends price and usage, receives alerts.
input bool   InpEnableTelegram  = false;                              // true = send Telegram when a price is crossed
input string InpTelegramBotToken = "";                                // Bot token from BotFather
input string InpTelegramChatId   = "";                                // Your Telegram chat id
input string InpTelegramProfitBotToken = "";                          // Second bot token: profit-side alerts only (remaining funds up). Empty = main bot sends everything
input bool   InpMt5Popup        = false;                              // true = MT5 popup on the PC (usually leave off)
input bool   InpVerboseLog      = false;                              // true = log every local price read (fills Experts log)

//--- constants
#define MAX_ALERTS           15
#define HTTP_TIMEOUT_MS      8000
#define LOG_PREFIX           "[GoldAlert] "

//--- alert local state
struct AlertState
{
   int      id;
   double   price;
   bool     enabled;
   int      side;        // -1 = price below alert, +1 = price above alert, 0 = unknown
   bool     valid;
   bool     notifyMain;  // app-set main/quiet flag: true = main bot, false = quiet (profit) bot when splitting
};

AlertState g_alerts[MAX_ALERTS];
int        g_alertCount     = 0;
int        g_configVersion  = -1;
string     g_symbol         = "";
double     g_prevMid        = 0.0;
bool       g_hasPrevPrice   = false;
bool       g_apiOk          = false;
bool       g_loggedApiOk    = false;
datetime   g_lastSyncTime   = 0;
datetime   g_lastSyncLocal  = 0;
datetime   g_lastErrorLog   = 0;
bool       g_filePaused     = false;
bool       g_notifySplit    = true;    // App setting (via server): true = split bots, false = main bot for all alerts
bool       g_useBark        = false;   // App setting (via server): true = Bark channel — skip Telegram entirely, the server mirrors triggers to Bark instead
int        g_syncSeconds    = 0;
long       g_lastCmdId      = 0;   // Last executed close_all command id (persisted via terminal global variables)
double     g_lastDesiredSyncAt = 0; // Last applied app-requested sync interval timestamp (persisted via terminal global variables)

int  ResolveSyncSeconds();
bool ApplySyncInterval(const bool startup);
void CheckDesiredSyncLight();
void ExecuteCloseAll(const int cmdId);
void ReportCommandResult(const int cmdId, const int closed, const int failed,
                         const double profit, const string err);
string EscapeJson(const string s);

//+------------------------------------------------------------------+
//| Expert initialization                                            |
//+------------------------------------------------------------------+
int OnInit()
{
   Print(LOG_PREFIX, "EA initialized v1.23");
   if(InpEnableTelegram && StringLen(InpTelegramBotToken) > 0 && StringLen(InpTelegramChatId) > 0)
      Print(LOG_PREFIX, "Telegram: on (direct, not via Cloudflare)");
   else
      Print(LOG_PREFIX, "Telegram: off");
   if(InpEnableTelegram && StringLen(InpTelegramProfitBotToken) > 0)
      Print(LOG_PREFIX, "Telegram profit bot: on (profit-side alerts go to the quiet bot)");

   if(!HasCloudApi())
   {
      Print(LOG_PREFIX, "ERROR: Set InpApiBaseUrl and InpApiToken");
      return(INIT_PARAMETERS_INCORRECT);
   }

   g_symbol = InpSymbol;
   if(StringLen(g_symbol) == 0)
      g_symbol = _Symbol;

   Print(LOG_PREFIX, "Symbol: ", g_symbol);
   Print(LOG_PREFIX, "API: ", NormalizeBaseUrl());

   if(!SymbolSelect(g_symbol, true))
      Print(LOG_PREFIX, "WARNING: SymbolSelect failed for ", g_symbol);

   ResetAlerts();

   if(GlobalVariableCheck("GoldAlert.LastCmdId"))
      g_lastCmdId = (long)GlobalVariableGet("GoldAlert.LastCmdId");

   if(GlobalVariableCheck("GoldAlert.LastDesiredSyncAt"))
      g_lastDesiredSyncAt = GlobalVariableGet("GoldAlert.LastDesiredSyncAt");

   if(!ApplySyncInterval(true))
      return(INIT_FAILED);

   // Immediate first sync
   SyncWithServer();

   return(INIT_SUCCEEDED);
}

//+------------------------------------------------------------------+
//| Expert deinitialization                                          |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
   EventKillTimer();
   Print(LOG_PREFIX, "EA stopped. Reason=", reason);
}

//+------------------------------------------------------------------+
//| Timer: re-read the interval file at least every minute. A sync  |
//| shorter than 60s keeps that shorter timer. The Cloudflare POST  |
//| still happens once per saved interval.                          |
//+------------------------------------------------------------------+
void OnTimer()
{
   ApplySyncInterval(false);
   int elapsed = (int)(TimeLocal() - g_lastSyncLocal);
   if(g_lastSyncLocal != 0 && elapsed >= 0 && elapsed < g_syncSeconds)
   {
      // On a long interval the next full sync can be an hour
      // away; poll just the desired interval (app setting) once
      // per timer tick (60s) so an app-side switch lands within
      // about a minute. Read-only request, no server state moves.
      if(g_syncSeconds > 60)
         CheckDesiredSyncLight();
      return;
   }
   SyncWithServer();
}

//+------------------------------------------------------------------+
//| Interval: input, unless gold-alert-interval.txt overrides it     |
//+------------------------------------------------------------------+
int ClampSyncSeconds(const int sec)
{
   if(sec < 3) return 3;
   if(sec > 3600) return 3600;
   return sec;
}

int ReadIntervalFile()
{
   if(!FileIsExist("gold-alert-interval.txt", FILE_COMMON))
      return -1;
   int fh = FileOpen("gold-alert-interval.txt", FILE_READ|FILE_TXT|FILE_ANSI|FILE_SHARE_READ|FILE_SHARE_WRITE|FILE_COMMON);
   if(fh == INVALID_HANDLE)
      return -1;
   string line = FileReadString(fh);
   FileClose(fh);
   StringTrimLeft(line);
   StringTrimRight(line);
   if(StringLen(line) < 1)
      return -1;
   for(int i = 0; i < StringLen(line); i++)
   {
      int ch = StringGetCharacter(line, i);
      if(ch < '0' || ch > '9')
         return -1;
   }
   return ClampSyncSeconds((int)StringToInteger(line));
}

bool WriteIntervalFile(const int seconds)
{
   // Binary write: byte-identical to what the Mac-side scripts
   // produce with printf (digits only, no trailing newline), so
   // ReadIntervalFile's digit check accepts it as-is.
   int fh = FileOpen("gold-alert-interval.txt", FILE_WRITE|FILE_BIN|FILE_ANSI|FILE_COMMON);
   if(fh == INVALID_HANDLE)
      return false;
   FileWriteString(fh, IntegerToString(ClampSyncSeconds(seconds)));
   FileClose(fh);
   return true;
}

int ResolveSyncSeconds()
{
   int fromFile = ReadIntervalFile();
   if(fromFile >= 3)
      return fromFile;
   return ClampSyncSeconds(InpSyncSeconds);
}

bool ApplySyncInterval(const bool startup)
{
   int sec = ResolveSyncSeconds();
   if(!startup && sec == g_syncSeconds)
      return true;
   // Look at least every minute. A shorter sync interval uses that interval.
   int timerSec = sec;
   if(timerSec > 60)
      timerSec = 60;
   if(!EventSetTimer(timerSec))
   {
      Print(LOG_PREFIX, "ERROR: EventSetTimer failed");
      return false;
   }
   g_syncSeconds = sec;
   if(startup)
      Print(LOG_PREFIX, "Sync every ", sec, "s: price, usage, and alerts in one request.");
   else
      Print(LOG_PREFIX, "Pull interval updated: ", sec, "s");
   return true;
}

//+------------------------------------------------------------------+
//| Tick: local cross detection only (no HTTP)                       |
//+------------------------------------------------------------------+
void OnTick()
{
   double bid = 0.0, ask = 0.0, mid = 0.0;
   if(!GetPrices(bid, ask, mid))
      return;

   if(!g_hasPrevPrice)
   {
      g_prevMid = mid;
      g_hasPrevPrice = true;
      InitAlertSides(mid);
      return;
   }

   CheckCrosses(g_prevMid, mid);
   g_prevMid = mid;
}

//+------------------------------------------------------------------+
//| Reset local alerts                                               |
//+------------------------------------------------------------------+
void ResetAlerts()
{
   g_alertCount = 0;
   for(int i = 0; i < MAX_ALERTS; i++)
   {
      g_alerts[i].id = 0;
      g_alerts[i].price = 0.0;
      g_alerts[i].enabled = false;
      g_alerts[i].side = 0;
      g_alerts[i].valid = false;
      g_alerts[i].notifyMain = true;
   }
}

//+------------------------------------------------------------------+
//| Get bid/ask/mid from SymbolInfoTick                              |
//+------------------------------------------------------------------+
bool GetPrices(double &bid, double &ask, double &mid)
{
   MqlTick tick;
   if(!SymbolInfoTick(g_symbol, tick))
   {
      // Fallback
      bid = SymbolInfoDouble(g_symbol, SYMBOL_BID);
      ask = SymbolInfoDouble(g_symbol, SYMBOL_ASK);
      if(bid <= 0.0 || ask <= 0.0)
         return false;
   }
   else
   {
      bid = tick.bid;
      ask = tick.ask;
   }

   mid = (bid + ask) / 2.0;
   return true;
}

//+------------------------------------------------------------------+
//| Digits / point helpers                                           |
//+------------------------------------------------------------------+
int PriceDigits()
{
   long digits = SymbolInfoInteger(g_symbol, SYMBOL_DIGITS);
   if(digits < 0) digits = _Digits;
   return (int)digits;
}

string FormatPrice(const double price)
{
   return DoubleToString(price, PriceDigits());
}

//+------------------------------------------------------------------+
//| Initialize side for each alert based on current price            |
//+------------------------------------------------------------------+
void InitAlertSides(const double price)
{
   for(int i = 0; i < g_alertCount; i++)
   {
      if(!g_alerts[i].valid || !g_alerts[i].enabled)
         continue;
      if(price < g_alerts[i].price)
         g_alerts[i].side = -1;
      else if(price > g_alerts[i].price)
         g_alerts[i].side = 1;
      else
         g_alerts[i].side = 0; // exactly on level — wait for leave then re-cross
   }
}

//+------------------------------------------------------------------+
//| Cross detection                                                  |
//+------------------------------------------------------------------+
void CheckCrosses(const double prevPrice, const double currPrice)
{
   if(g_filePaused)
      return;
   for(int i = 0; i < g_alertCount; i++)
   {
      if(!g_alerts[i].valid || !g_alerts[i].enabled)
         continue;

      double ap = g_alerts[i].price;

      // UP: previous below, current at/above
      if(prevPrice < ap && currPrice >= ap)
      {
         // Only fire if we were on the below side (or unknown after sync)
         if(g_alerts[i].side <= 0)
         {
            Print(LOG_PREFIX, "ALERT UP: ", FormatPrice(ap), "  curr=", FormatPrice(currPrice));
            NotifyTrigger(g_alerts[i].id, currPrice, ap, "UP");
            g_alerts[i].enabled = false; // one-shot: wait until user re-enables on web
            g_alerts[i].side = 1;
         }
         else
         {
            g_alerts[i].side = 1;
         }
      }
      // DOWN: previous above, current at/below
      else if(prevPrice > ap && currPrice <= ap)
      {
         if(g_alerts[i].side >= 0)
         {
            Print(LOG_PREFIX, "ALERT DOWN: ", FormatPrice(ap), "  curr=", FormatPrice(currPrice));
            NotifyTrigger(g_alerts[i].id, currPrice, ap, "DOWN");
            g_alerts[i].enabled = false;
            g_alerts[i].side = -1;
         }
         else
         {
            g_alerts[i].side = -1;
         }
      }
      else
      {
         // Update side without trigger while staying on one side
         if(currPrice < ap)
            g_alerts[i].side = -1;
         else if(currPrice > ap)
            g_alerts[i].side = 1;
      }
   }
}

//+------------------------------------------------------------------+
//| One request: send price + usage, receive the latest alerts.     |
//+------------------------------------------------------------------+
void SyncWithServer()
{
   double bid = 0.0, ask = 0.0, mid = 0.0;
   if(GetPrices(bid, ask, mid))
   {
      if(InpVerboseLog)
         Print(LOG_PREFIX, "Price: ", FormatPrice(mid), "  bid=", FormatPrice(bid), "  ask=", FormatPrice(ask));
   }
   else
   {
      LogErrorThrottled("ERROR: Cannot read prices for " + g_symbol);
      mid = 0.0;
   }

   SyncOnce(bid, ask, mid);
   g_lastSyncTime = TimeCurrent();
   g_lastSyncLocal = TimeLocal();
}

bool HasCloudApi()
{
   if(StringLen(InpApiBaseUrl) < 8)
      return false;
   if(StringFind(InpApiBaseUrl, "your-worker") >= 0)
      return false;
   if(StringLen(InpApiToken) < 1)
      return false;
   return true;
}

void NotifyTrigger(const int alertId, const double price, const double triggerPrice, const string direction)
{
   string msg = FormatPrice(triggerPrice) + " _ " + FormatPrice(price);
   if(InpMt5Popup)
      Alert(msg);
   // 先发 Telegram、再上报服务器（2026-11-24 ren 同意调序提速）：Telegram
   // 是直达手机的通知，早一刻是一刻；上报（/api/alert-trigger）只管把该行
   // 标记为 triggered、让手机/网页显示「已用」，晚几百毫秒无所谓。旧顺序
   // 里 Telegram 排在上报后面，白白被 Cloudflare 一趟来回（数百 ms）堵住。
   // SendTrigger 本身是 2026-11-16 补上的（此前漏调，触发只弹窗 +
   // Telegram、服务器无从标记）。
   SendTelegram(msg, TriggerUsesProfitBot(alertId));
   if(HasCloudApi())
      SendTrigger(alertId, price, triggerPrice, direction);
}

// 触发分流（ren 2026-12-02 定，最终版）：主/副在 app 设定提醒
// 时就分好类、随每条提醒下发（notifyMain，见 AlertState）：
// app 按保存当下的现价与持仓方向判定——价格进一步走坏的一侧
// 是主通知（走主机器人，Telegram 里保持有声音，手机震动＋手
// 表提醒），走好的一侧是副通知（走第二个机器人，Telegram 里
// 把那个对话的声音设为「无」，只亮屏不震动）。EA 只照标记
// 发，不再自己算。但先看通知方式（g_notifySplit，同样是 app
// 设置）：全部通知时不分流，主副标记一概不管、全部走主机器
// 人（ren 2026-12-02 特别叮嘱）。没填第二个机器人 token、或
// 找不到这条提醒的标记时，也都走主机器人（不漏响）。
bool TriggerUsesProfitBot(const int alertId)
{
   if(!g_notifySplit)
      return false;
   if(StringLen(InpTelegramProfitBotToken) < 10)
      return false;
   for(int i = 0; i < g_alertCount; i++)
   {
      if(g_alerts[i].valid && g_alerts[i].id == alertId)
         return !g_alerts[i].notifyMain;
   }
   return false;
}

void SendTelegram(const string text, const bool useProfitBot)
{
   if(g_useBark)
      return;   // Bark channel: the trigger report still goes to the server, which mirrors it to Bark.
   if(!InpEnableTelegram)
      return;
   string botToken = useProfitBot ? InpTelegramProfitBotToken : InpTelegramBotToken;
   if(StringLen(botToken) < 10 || StringLen(InpTelegramChatId) < 1)
   {
      LogErrorThrottled("ERROR: Telegram is on but Bot Token or Chat ID is empty");
      return;
   }

   string url = "https://api.telegram.org/bot" + botToken + "/sendMessage";
   string body = "{\"chat_id\":\"" + InpTelegramChatId + "\",\"text\":\"" + text + "\",\"disable_web_page_preview\":true}";

   char post[];
   char result[];
   string resultHeaders = "";
   int n = StringToCharArray(body, post, 0, WHOLE_ARRAY, CP_UTF8);
   if(n > 0)
      ArrayResize(post, n - 1);

   ResetLastError();
   int code = WebRequest("POST", url, "Content-Type: application/json\r\n", HTTP_TIMEOUT_MS, post, result, resultHeaders);
   int err = GetLastError();
   if(code == -1)
   {
      string msg = "ERROR: Telegram WebRequest failed. Error=" + IntegerToString(err);
      if(err == 4060)
         msg += " | Add https://api.telegram.org in Tools - Options - Expert Advisors - Allow WebRequest";
      Print(LOG_PREFIX, msg);
      return;
   }
   if(code < 200 || code >= 300)
   {
      Print(LOG_PREFIX, "ERROR: Telegram HTTP ", code, " ", CharArrayToString(result, 0, 180, CP_UTF8));
      return;
   }
   Print(LOG_PREFIX, useProfitBot ? "Telegram sent (profit bot)" : "Telegram sent");
}

//+------------------------------------------------------------------+
//| HTTP helpers                                                     |
//+------------------------------------------------------------------+
void LogErrorThrottled(const string msg)
{
   datetime now = TimeCurrent();
   if(g_lastErrorLog != 0 && (now - g_lastErrorLog) < 60)
      return;
   g_lastErrorLog = now;
   Print(LOG_PREFIX, msg);
}

string NormalizeBaseUrl()
{
   string base = InpApiBaseUrl;
   // strip trailing slash
   while(StringLen(base) > 0 && StringGetCharacter(base, StringLen(base) - 1) == '/')
      base = StringSubstr(base, 0, StringLen(base) - 1);
   return base;
}

string AuthHeaders()
{
   return "Content-Type: application/json\r\nAuthorization: Bearer " + InpApiToken + "\r\n";
}

bool HttpRequest(const string method, const string url, const string body,
                 string &outBody, int &outStatus)
{
   outBody = "";
   outStatus = -1;

   char post[];
   char result[];
   string resultHeaders = "";

   ArrayResize(post, 0);
   if(StringLen(body) > 0)
   {
      int n = StringToCharArray(body, post, 0, WHOLE_ARRAY, CP_UTF8);
      // StringToCharArray includes terminating 0 — remove it for HTTP body
      if(n > 0)
         ArrayResize(post, n - 1);
   }

   ResetLastError();
   int code = WebRequest(method, url, AuthHeaders(), HTTP_TIMEOUT_MS, post, result, resultHeaders);
   int err = GetLastError();

   if(code == -1)
   {
      string msg = "ERROR: WebRequest failed. Error=" + IntegerToString(err);
      if(err == 4060)
         msg += " | Add URL in Tools → Options → Expert Advisors → Allow WebRequest: " + NormalizeBaseUrl();
      else if(err == 4014)
         msg += " | WebRequest not permitted";
      else
         msg += " | Check network / URL / SSL. Base URL=" + NormalizeBaseUrl();
      LogErrorThrottled(msg);
      g_apiOk = false;
      g_loggedApiOk = false;
      return false;
   }

   outStatus = code;
   outBody = CharArrayToString(result, 0, WHOLE_ARRAY, CP_UTF8);

   if(code < 200 || code >= 300)
   {
      LogErrorThrottled("ERROR: HTTP " + IntegerToString(code) + "  body=" + StringSubstr(outBody, 0, 200));
      g_apiOk = false;
      g_loggedApiOk = false;
      return false;
   }

   g_apiOk = true;
   return true;
}

//+------------------------------------------------------------------+
//| POST /api/ea/heartbeat                                           |
//+------------------------------------------------------------------+
bool PostHeartbeat(const double bid, const double ask, const double price)
{
   string url = NormalizeBaseUrl() + "/api/ea/heartbeat";
   string body = "{";
   body += "\"symbol\":\"" + EscapeJson(g_symbol) + "\",";
   body += "\"bid\":" + DoubleToString(bid, PriceDigits()) + ",";
   body += "\"ask\":" + DoubleToString(ask, PriceDigits()) + ",";
   body += "\"price\":" + DoubleToString(price, PriceDigits()) + ",";
   body += "\"timestamp\":\"" + TimeToString(TimeCurrent(), TIME_DATE|TIME_SECONDS) + "\"";
   body += "}";

   string resp;
   int status;
   if(!HttpRequest("POST", url, body, resp, status))
      return false;

   // Optionally read config_version from heartbeat response
   int ver = JsonGetInt(resp, "config_version", -1);
   if(ver >= 0 && ver != g_configVersion)
   {
      // Will refresh in FetchConfig
   }

   return true;
}

//+------------------------------------------------------------------+
//| Adopt an app-requested sync interval found in a server response  |
//+------------------------------------------------------------------+
void AdoptDesiredSync(const string resp)
{
   double desiredSyncAt = JsonGetDouble(resp, "desired_sync_at", 0);
   int desiredSyncSec = JsonGetInt(resp, "desired_sync_seconds", 0);
   if(desiredSyncAt > g_lastDesiredSyncAt && desiredSyncSec >= 3 && desiredSyncSec <= 3600)
   {
      g_lastDesiredSyncAt = desiredSyncAt;
      GlobalVariableSet("GoldAlert.LastDesiredSyncAt", desiredSyncAt);
      if(WriteIntervalFile(desiredSyncSec))
         Print(LOG_PREFIX, "Sync interval set from app: ", desiredSyncSec, "s");
      ApplySyncInterval(false);
   }
}

//+------------------------------------------------------------------+
//| Lightweight desired-interval poll while on a long sync interval  |
//+------------------------------------------------------------------+
void CheckDesiredSyncLight()
{
   string url = NormalizeBaseUrl() + "/api/config";
   string resp;
   int status;
   if(!HttpRequest("GET", url, "", resp, status))
      return; // quiet: the next full sync will sort it out
   AdoptDesiredSync(resp);
}

//+------------------------------------------------------------------+
//| One request: send price + usage, receive the latest alerts       |
//+------------------------------------------------------------------+
bool SyncOnce(const double bid, const double ask, const double currentPrice)
{
   string body = "{\"symbol\":\"" + EscapeJson(g_symbol) + "\"";
   body += ",\"bid\":" + DoubleToString(bid, PriceDigits());
   body += ",\"ask\":" + DoubleToString(ask, PriceDigits());
   body += ",\"price\":" + DoubleToString(currentPrice, PriceDigits());
   body += ",\"version\":" + IntegerToString(g_configVersion);
   body += ",\"interval\":" + IntegerToString(g_syncSeconds);
   body += ",\"positions\":" + IntegerToString(PositionsTotal());
   body += ",\"alerts\":[";
   bool first = true;
   for(int i = 0; i < g_alertCount; i++)
   {
      if(!g_alerts[i].valid || g_alerts[i].id <= 0)
         continue;
      if(!first)
         body += ",";
      first = false;
      body += "{\"id\":" + IntegerToString(g_alerts[i].id);
      body += ",\"enabled\":";
      body += (g_alerts[i].enabled ? "true" : "false");
      body += "}";
   }
   body += "]}";

   string url = NormalizeBaseUrl() + "/api/ea/sync";
   string resp;
   int status;
   if(!HttpRequest("POST", url, body, resp, status))
   {
      LogErrorThrottled("ERROR: Invalid API response (sync)");
      return false;
   }

   if(StringFind(resp, "\"alerts\"") < 0 && StringFind(resp, "version") < 0)
   {
      LogErrorThrottled("ERROR: JSON parse failed (config missing fields)");
      return false;
   }

   int version = JsonGetInt(resp, "version", -1);
   if(version < 0)
   {
      LogErrorThrottled("ERROR: JSON parse failed (version)");
      return false;
   }

   // Close-all command (rides this sync response as a flat field).
   // Checked before the version early-return below: a command must be
   // picked up even when the alert config has not changed.
   int closeAllId = JsonGetInt(resp, "close_all_id", 0);
   if(closeAllId > 0 && closeAllId > (int)g_lastCmdId)
      ExecuteCloseAll(closeAllId);

   // Notify mode (app setting, rides this sync response as a flat
   // field): true = split (loss alerts to the main bot, profit
   // alerts to the quiet profit bot), false = everything to the
   // main bot. Checked before the version early-return below, like
   // close_all_id, so a mode-only change is picked up at once.
   g_notifySplit = JsonGetBool(resp, "notify_split", true);

   // Notification channel (app setting, flat field like
   // notify_split, also checked before the version early-return):
   // true = Bark channel — SendTelegram becomes a no-op and the
   // server forwards the trigger report to Bark instead; false =
   // Telegram channel as before.
   g_useBark = JsonGetBool(resp, "use_bark", false);

   // Desired sync interval (app setting, rides this sync response
   // as flat fields like notify_split; checked before the version
   // early-return below). The Mac watcher also applies these from
   // the file side, so the two paths are idempotent.
   AdoptDesiredSync(resp);

   if(version == g_configVersion && g_alertCount >= 0 && g_configVersion >= 0)
      return true;

   bool alertsEnabled = JsonGetBool(resp, "alerts_enabled", true);
   g_filePaused = !alertsEnabled;
   if(!alertsEnabled)
   {
      ResetAlerts();
      g_configVersion = version;
      Print(LOG_PREFIX, "Remote pause: alerts disabled");
      return true;
   }

   // Parse alerts array
   AlertState newAlerts[MAX_ALERTS];
   int newCount = 0;
   for(int i = 0; i < MAX_ALERTS; i++)
   {
      newAlerts[i].id = 0;
      newAlerts[i].price = 0.0;
      newAlerts[i].enabled = false;
      newAlerts[i].side = 0;
      newAlerts[i].valid = false;
      newAlerts[i].notifyMain = true;
   }

   int pos = StringFind(resp, "\"alerts\"");
   if(pos < 0)
   {
      LogErrorThrottled("ERROR: JSON parse failed (alerts)");
      return false;
   }

   int arrStart = StringFind(resp, "[", pos);
   int arrEnd   = FindMatchingBracket(resp, arrStart, '[', ']');
   if(arrStart < 0 || arrEnd < 0)
   {
      LogErrorThrottled("ERROR: JSON parse failed (alerts array)");
      return false;
   }

   string arr = StringSubstr(resp, arrStart + 1, arrEnd - arrStart - 1);
   // Split objects by '{...}'
   int search = 0;
   while(newCount < MAX_ALERTS)
   {
      int o1 = StringFind(arr, "{", search);
      if(o1 < 0) break;
      int o2 = FindMatchingBracket(arr, o1, '{', '}');
      if(o2 < 0) break;

      string obj = StringSubstr(arr, o1, o2 - o1 + 1);
      int id = JsonGetInt(obj, "id", 0);
      double price = JsonGetDouble(obj, "price", 0.0);
      bool enabled = JsonGetBool(obj, "enabled", true);
      bool notifyMain = JsonGetBool(obj, "notify_main", true);

      if(id > 0 && price > 0.0)
      {
         newAlerts[newCount].id = id;
         newAlerts[newCount].price = price;
         newAlerts[newCount].enabled = enabled;
         newAlerts[newCount].valid = true;
         newAlerts[newCount].notifyMain = notifyMain;
         newAlerts[newCount].side = 0;

         // Preserve side if same id+price existed
         for(int k = 0; k < g_alertCount; k++)
         {
            if(g_alerts[k].valid && g_alerts[k].id == id &&
               MathAbs(g_alerts[k].price - price) < 1e-8)
            {
               newAlerts[newCount].side = g_alerts[k].side;
               break;
            }
         }
         newCount++;
      }
      search = o2 + 1;
   }

   // Apply
   for(int i = 0; i < MAX_ALERTS; i++)
      g_alerts[i] = newAlerts[i];
   g_alertCount = newCount;
   g_configVersion = version;

   // Init sides for new/unknown
   for(int i = 0; i < g_alertCount; i++)
   {
      if(g_alerts[i].side == 0 && currentPrice > 0.0)
      {
         if(currentPrice < g_alerts[i].price)
            g_alerts[i].side = -1;
         else if(currentPrice > g_alerts[i].price)
            g_alerts[i].side = 1;
      }
   }

   if(!g_loggedApiOk)
   {
      Print(LOG_PREFIX, "API connected");
      g_loggedApiOk = true;
   }
   Print(LOG_PREFIX, "Config version: ", g_configVersion);
   Print(LOG_PREFIX, "Loaded ", g_alertCount, " alerts");
   if(InpVerboseLog)
   {
      for(int i = 0; i < g_alertCount; i++)
         Print(LOG_PREFIX, "  Alert[", g_alerts[i].id, "] = ", FormatPrice(g_alerts[i].price));
   }

   return true;
}

//+------------------------------------------------------------------+
//| Close-all command from the watch app (via the server).           |
//| One-shot: the command id is persisted before reporting, so a     |
//| restart or a repeated response can never execute it twice.       |
//| This EA can only CLOSE positions — there is no open-order code.  |
//+------------------------------------------------------------------+
void ExecuteCloseAll(const int cmdId)
{
   int    closed = 0;
   int    failed = 0;
   double profit = 0.0;
   string err    = "";
   int    total  = PositionsTotal();

   if(!TerminalInfoInteger(TERMINAL_TRADE_ALLOWED))
   {
      failed = total;
      err = "MT5 算法交易未开启";
   }
   else if(!MQLInfoInteger(MQL_TRADE_ALLOWED))
   {
      failed = total;
      err = "EA 交易未允许";
   }
   else
   {
      CTrade trade;
      trade.SetDeviationInPoints(50);
      for(int i = total - 1; i >= 0; i--)
      {
         ulong ticket = PositionGetTicket(i);
         if(ticket == 0)
            continue;
         double p = PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP);
         trade.SetTypeFillingBySymbol(PositionGetString(POSITION_SYMBOL));
         if(trade.PositionClose(ticket))
         {
            closed++;
            profit += p;
         }
         else
         {
            failed++;
            if(StringLen(err) == 0)
               err = trade.ResultRetcodeDescription();
         }
      }
   }

   g_lastCmdId = cmdId;
   GlobalVariableSet("GoldAlert.LastCmdId", (double)cmdId);

   Print(LOG_PREFIX, "CloseAll #", cmdId, ": closed=", closed,
         " failed=", failed, " profit=", DoubleToString(profit, 2),
         StringLen(err) > 0 ? " err=" + err : "");

   ReportCommandResult(cmdId, closed, failed, profit, err);
}

//+------------------------------------------------------------------+
//| Report a close-all result via a minimal sync POST                |
//+------------------------------------------------------------------+
void ReportCommandResult(const int cmdId, const int closed, const int failed,
                         const double profit, const string err)
{
   string body = "{\"command_result\":{";
   body += "\"id\":" + IntegerToString(cmdId);
   body += ",\"closed\":" + IntegerToString(closed);
   body += ",\"failed\":" + IntegerToString(failed);
   body += ",\"profit\":" + DoubleToString(profit, 2);
   body += ",\"error\":\"" + EscapeJson(err) + "\"";
   body += "}}";

   string url = NormalizeBaseUrl() + "/api/ea/sync";
   string resp;
   int status;
   if(!HttpRequest("POST", url, body, resp, status))
      Print(LOG_PREFIX, "ERROR: CloseAll result report failed (id=", cmdId, ")");
}

//+------------------------------------------------------------------+
//| POST /api/alert-trigger                                          |
//+------------------------------------------------------------------+
bool SendTrigger(const int alertId, const double price, const double triggerPrice, const string direction)
{
   string url = NormalizeBaseUrl() + "/api/alert-trigger";
   string body = "{";
   body += "\"alert_id\":" + IntegerToString(alertId) + ",";
   body += "\"price\":" + DoubleToString(price, PriceDigits()) + ",";
   body += "\"trigger_price\":" + DoubleToString(triggerPrice, PriceDigits()) + ",";
   body += "\"direction\":\"" + direction + "\"";
   body += "}";

   string resp;
   int status;
   if(!HttpRequest("POST", url, body, resp, status))
   {
      Print(LOG_PREFIX, "ERROR: Trigger send failed");
      return false;
   }

   // Check skipped
   if(StringFind(resp, "\"skipped\":true") >= 0 || StringFind(resp, "\"skipped\": true") >= 0)
   {
      Print(LOG_PREFIX, "Trigger skipped by server (duplicate protection)");
      return true;
   }

   Print(LOG_PREFIX, "Trigger sent successfully");
   return true;
}

//+------------------------------------------------------------------+
//| Lightweight JSON helpers (no external libs)                      |
//+------------------------------------------------------------------+
string EscapeJson(const string s)
{
   string r = s;
   StringReplace(r, "\\", "\\\\");
   StringReplace(r, "\"", "\\\"");
   return r;
}

int FindMatchingBracket(const string s, const int openPos, const ushort openCh, const ushort closeCh)
{
   if(openPos < 0 || openPos >= StringLen(s)) return -1;
   int depth = 0;
   bool inString = false;
   for(int i = openPos; i < StringLen(s); i++)
   {
      ushort ch = StringGetCharacter(s, i);
      if(ch == '"' )
      {
         // check escape
         int bs = 0;
         int j = i - 1;
         while(j >= 0 && StringGetCharacter(s, j) == '\\')
         {
            bs++;
            j--;
         }
         if((bs % 2) == 0)
            inString = !inString;
         continue;
      }
      if(inString) continue;
      if(ch == openCh) depth++;
      else if(ch == closeCh)
      {
         depth--;
         if(depth == 0) return i;
      }
   }
   return -1;
}

bool JsonFindKeyValue(const string json, const string key, string &valueOut)
{
   valueOut = "";
   string pattern = "\"" + key + "\"";
   int pos = StringFind(json, pattern);
   if(pos < 0) return false;

   int colon = StringFind(json, ":", pos + StringLen(pattern));
   if(colon < 0) return false;

   int i = colon + 1;
   int len = StringLen(json);
   // skip whitespace
   while(i < len)
   {
      ushort c = StringGetCharacter(json, i);
      if(c == ' ' || c == '\n' || c == '\r' || c == '\t')
         i++;
      else
         break;
   }
   if(i >= len) return false;

   ushort first = StringGetCharacter(json, i);
   if(first == '"')
   {
      int end = i + 1;
      while(end < len)
      {
         ushort c = StringGetCharacter(json, end);
         if(c == '\\') { end += 2; continue; }
         if(c == '"') break;
         end++;
      }
      valueOut = StringSubstr(json, i + 1, end - i - 1);
      return true;
   }

   // number / bool / null
   int end2 = i;
   while(end2 < len)
   {
      ushort c = StringGetCharacter(json, end2);
      if(c == ',' || c == '}' || c == ']' || c == ' ' || c == '\n' || c == '\r' || c == '\t')
         break;
      end2++;
   }
   valueOut = StringSubstr(json, i, end2 - i);
   return true;
}

int JsonGetInt(const string json, const string key, const int defVal)
{
   string v;
   if(!JsonFindKeyValue(json, key, v)) return defVal;
   return (int)StringToInteger(v);
}

double JsonGetDouble(const string json, const string key, const double defVal)
{
   string v;
   if(!JsonFindKeyValue(json, key, v)) return defVal;
   return StringToDouble(v);
}

bool JsonGetBool(const string json, const string key, const bool defVal)
{
   string v;
   if(!JsonFindKeyValue(json, key, v)) return defVal;
   if(v == "true" || v == "1") return true;
   if(v == "false" || v == "0") return false;
   return defVal;
}
//+------------------------------------------------------------------+
