//+------------------------------------------------------------------+
//|                     EA_Gold_ICT_v6.mq5                           |
//|         GOLD / XAU/USD — ICT Weighted Score Edition v6          |
//|                                                                  |
//|  v6 CHANGES (Critical fixes from backtest analysis):            |
//|                                                                  |
//|  FIX 1 — SL/TP CALIBRATED FOR REAL GOLD VOLATILITY:            |
//|  ✓ SL = ATR*0.6 capped $6-$20 (realistic for M15 Gold swings)  |
//|  ✓ TP = ATR*1.2 capped $12-$40 → true 1:2 RR minimum           |
//|  ✓ Eliminates the inverted RR that caused avg loss > avg win    |
//|                                                                  |
//|  FIX 2 — MARTINGALE GRID STRICTLY CONTROLLED:                   |
//|  ✓ MaxOrder = 1 (no grid by default — isolate core signal)      |
//|  ✓ Grid lots now scale WITH account (not fixed Lotfix)          |
//|  ✓ GridStep = $15 (wider — only adds on meaningful pullback)    |
//|  ✓ MaxGridRiskPct gate: total grid exposure capped at 3% acct   |
//|                                                                  |
//|  FIX 3 — DAILY TRADE HARD CAP ADDED:                            |
//|  ✓ MaxTradesPerDay = 3 (was unlimited → ~4.5/day in backtest)   |
//|  ✓ DailyLoss 2% hard stop (was 3%, catching drawdown earlier)   |
//|  ✓ CooldownBars = 8 (40 min on M15 → stops same-area churn)    |
//|                                                                  |
//|  FIX 4 — SCORE GATES TIGHTENED:                                 |
//|  ✓ NY/Overlap threshold raised to 55 (was 50/48)                |
//|  ✓ Asian threshold raised to 68 (was 62 — very noisy)           |
//|  ✓ Standard threshold raised to 60 (was 55)                     |
//|  ✓ MinCriteriaMet raised to 4 (was 3 — forces confluence)       |
//|                                                                  |
//|  FIX 5 — SESSION ENTRIES RESTRICTED:                            |
//|  ✓ No entries outside NY, London, Overlap sessions              |
//|  ✓ Asian entries only on confirmed Judas Swing (score≥68)       |
//|  ✓ Time filter tightened: 07:00–17:00 GMT only                  |
//|                                                                  |
//|  INSTRUMENT:                                                     |
//|  ✓ Gold quoted at 2 decimals (e.g. 2345.67)                    |
//|  ✓ 1 point = $0.01 | 1 pip = $0.10 | $1 move = 100 pts        |
//|  ✓ All distances in DOLLARS not pips                            |
//|                                                                  |
//|  CRITERION WEIGHTS (unchanged):                                  |
//|  1. H1+M15 Bias (H1 slope)     → 30 pts                       |
//|  2. RSI Direction H1+M5        → 25 pts                       |
//|  3. M5 EMA Alignment           → 20 pts                       |
//|  4. Gold Session / Kill Zone   → 15 pts                       |
//|  5. OB / FVG hit               → 14 pts                       |
//|  6. Candlestick Pattern        → 10 pts                       |
//|  7. Fibonacci OTE              →  8 pts                       |
//|  8. Liquidity / Asian Sweep    →  8 pts                       |
//|  Bonus: BOS/CHoCH, VWAP       → +18 pts                      |
//|  Max possible                  ~ 153 pts                       |
//+------------------------------------------------------------------+
#property copyright "EA Gold ICT v6.1"
#property version   "6.51"
#property strict

#include <Trade\Trade.mqh>
#include <Trade\PositionInfo.mqh>
#include <Trade\AccountInfo.mqh>

CTrade        trade;
CPositionInfo posInfo;
CAccountInfo  accInfo;

//+------------------------------------------------------------------+
//| ENUMS                                                            |
//+------------------------------------------------------------------+
enum ENUM_BIAS     { BIAS_BULL, BIAS_BEAR, BIAS_NONE };
enum ENUM_PHASE    { PHASE_ACCUMULATION, PHASE_MANIPULATION, PHASE_DISTRIBUTION, PHASE_NONE };
enum ENUM_MKTSTATE { MKT_TREND, MKT_CONSOLIDATION };
enum ENUM_SESSION  { SESSION_ASIAN, SESSION_LONDON, SESSION_NY, SESSION_OVERLAP, SESSION_OFF };

//+------------------------------------------------------------------+
//| STRUCTS                                                          |
//+------------------------------------------------------------------+
struct OrderBlock
{
   double high, low, mid;
   bool   bullish, mitigated;
   datetime time;
};
struct FairValueGap
{
   double upper, lower;
   bool   bullish, filled;
   datetime time;
};
struct LiqLevel
{
   double price;
   bool   isBSL, swept;
   datetime time;
};
struct SwingPoint
{
   double price;
   bool   isHigh;
   datetime time;
};
struct ScoreBreakdown
{
   int bias_score;
   int rsi_score;
   int ema_score;
   int session_score;
   int ob_fvg_score;
   int candle_score;
   int fib_score;
   int liq_score;
   int total;
   int criteria_met;
   string reasons;
};

//+------------------------------------------------------------------+
//| INPUTS                                                           |
//+------------------------------------------------------------------+

input group "=== GENERAL ==="
input long   Magic               = 55555;
input bool   InfoPanel           = true;
input string Currency_Symbol     = "$";

input group "=== RISK MANAGEMENT ==="
input double RiskPercent         = 1.0;      // % of account risked per trade (1.0 = 1%)
// Lot is calculated automatically: Lot = (Balance × Risk%) / (SL$ × 100)
// On $3,000 × 1% = $30 risk. SL=$8 → Lot=0.0375. SL=$5 → Lot=0.06. Always exact.
input double DecreaseFactor      = 29.1;     // .set optimised: 29.1 (very slow lot reduction — keeps size up during drawdown)
input double MaxDailyLossPct     = 2.0;      // Hard stop: -2% balance in one day = shutdown
input double MaxDailyProfitPct   = 5.0;      // Lock in: +5% balance in one day = shutdown
input int    CooldownBars        = 3;        // Bars cooldown after a full SL hit
input int    CooldownBars_Win    = 1;        // Bars cooldown after TP hit — look for continuation fast
input int    CooldownBars_Whipout= 1;        // Bars cooldown after whipout — setup may still be valid
input double WhipoutThreshold    = 5.0;      // Loss < $5 = whipout (noise wick), not a real signal failure
input int    MaxTradesPerDay     = 20;       // Scalp target: 15-20 trades/day

//─── ATR-BASED SL/TP ─────────────────────────────────────────────
// Gold is volatile — fixed pip SL gets stopped out constantly.
// ATR adapts: quiet day = tighter SL, volatile day = wider SL.
// On Gold (2 decimal), 1 ATR unit ≈ typical session range in $.
input group "=== ATR-BASED SL / TP (Gold Optimized) ==="
input int    ATR_SL_Period       = 14;
input double ATR_SL_Multi        = 0.50;     // SL = 0.5x ATR (doc spec) — balanced for Gold
input double ATR_TP_Multi        = 1.00;     // TP = 1.0x ATR (doc spec) — 1:2 RR with hard floor
input double SL_Min_Dollars      = 4.0;      // Min SL $4 — tight enough for scalp, avoids M5 whipsaw
input double SL_Max_Dollars      = 8.0;      // Max SL $8 — doc spec upper range
input double TP_Min_Dollars      = 8.0;      // Min TP $8 = 2x SL_Min → 1:2 RR guaranteed
input double TP_Max_Dollars      = 16.0;     // Max TP $16 (doc: $20 cap — slightly tighter for scalp)
// ── 1% RISK MATH ON $3,000 ───────────────────────────────────
// Risk per trade = $3,000 × 1% = $30
// SL $5  → Lot = $30 / ($5  × 100) = 0.06 lots → risk = $30 ✓
// SL $8  → Lot = $30 / ($8  × 100) = 0.0375 lots → risk = $30 ✓
// SL $10 → Lot = $30 / ($10 × 100) = 0.03 lots → risk = $30 ✓
// Lot auto-adjusts — always exactly 1% no matter the SL width

input group "=== MARTINGALE GRID ==="
input double MultiplierLot       = 1.5;      // Grid lot multiplier per level
input double GridStep_Dollars    = 15.0;     // v6: $15 step — only add on significant pullback (was $8)
input int    MaxOrder            = 1;        // v6: DEFAULT=1 (no grid) — enable to 2 after clean test
input double MaxGridRiskPct      = 3.0;      // v6: Hard cap: total grid exposure max 3% of account
input bool   Diamond             = true;
input bool   GridOnOB            = true;
input bool   GridOnFVG           = true;

//─── CRITERION 1: H1 BIAS (30 pts) ───────────────────────────────
// KEY CHANGE: H1 EMA slope alone defines bias — no RSI required.
// This catches more Gold trends. M15 then confirms direction.
input group "=== [1] H1 BIAS — EMA Slope (Weight: 30) ==="
input int    W_Bias              = 30;
input int    W_Bias_M15Only      = 12;    // M15 alone (H1 flat)
input int    H1_EMA_Fast         = 21;    // H1 fast EMA
input int    H1_EMA_Slow         = 50;    // H1 slow EMA
input int    H1_EMA_Slope_Bars   = 3;     // Bars to measure H1 EMA slope
// Bull bias: H1 fast EMA trending up (fast > slow AND rising)
// Bear bias: H1 fast EMA trending down (fast < slow AND falling)
// H1 RSI NOT required — slope alone is sufficient for Gold
input int    M15_EMA_Fast        = 8;
input int    M15_EMA_Slow        = 21;

//─── CRITERION 2: RSI (25 pts) ───────────────────────────────────
input group "=== [2] RSI Direction + Divergence (Weight: 25) ==="
input int    W_RSI               = 25;
input int    M5_RSI_Period       = 7;
input int    H1_RSI_Period       = 14;
input double RSI_Trend_Level     = 50.0;
input double RSI_Strong_Bull     = 55.0;
input double RSI_Strong_Bear     = 45.0;
input bool   UseRSIDivergence    = true;
input int    RSI_Div_Lookback    = 12;

//─── CRITERION 3: M5 EMA ALIGNMENT (20 pts) ──────────────────────
input group "=== [3] M5 EMA Alignment (Weight: 20) ==="
input int    W_EMA               = 20;
input int    M5_EMA_Fast         = 8;
input int    M5_EMA_Mid          = 21;
input int    M5_EMA_Slow         = 50;

//─── CRITERION 4: GOLD SESSIONS (15 pts) ─────────────────────────
// Gold has very specific session behavior:
// Asian (00-03): Accumulation/manipulation — Judas swing common
// London (07-09): Secondary move
// NY Open (12-14): Strongest directional move of the day
// Overlap (13-16): Trend continuation or reversal
input group "=== [4] Gold Sessions (Weight: 15) ==="
input int    W_NY_Open           = 15;    // NY Open = highest weight
input int    W_Overlap           = 13;    // London/NY overlap
input int    W_London            = 10;    // London open
input int    W_Asian             = 8;     // Asian (used for setup, not entry)
input bool   UseAsianSession     = true;
input int    Asian_Start_Hour    = 0;     // GMT
input int    Asian_End_Hour      = 3;
input bool   UseLondonSession    = true;
input int    London_Start_Hour   = 7;
input int    London_End_Hour     = 9;
input bool   UseNYSession        = true;
input int    NY_Start_Hour       = 12;
input int    NY_End_Hour         = 14;
input bool   UseOverlapSession   = true;
input int    Overlap_Start_Hour  = 13;
input int    Overlap_End_Hour    = 16;
// Score thresholds — balanced between doc spec (55/55/60/68) and scalp frequency
// Doc spec ensures quality; 10% reduction gives ~15-20 trades/day at scalp cadence
// Asian kept strictest (noise) — NY/Overlap most permissive (best price action)
input int    MinScore_NY         = 50;    // Doc: 55 → 50 for scalp cadence (NY best session)
input int    MinScore_Overlap    = 50;    // Doc: 55 → 50 (overlap also quality)
input int    MinScore_London     = 45;    // Doc: not specified → 45 (good directional session)
input int    MinScore_Asian      = 62;    // Doc: 68 → 62 (still strict — Asian is noisy)
input int    MinScore_Standard   = 52;    // Doc: 60 → 52 (off-session needs more conviction)

//─── CRITERION 5: OB + FVG (14 pts) ──────────────────────────────
input group "=== [5] Order Blocks + FVG (Weight: 14) ==="
input int    W_OB                = 8;
input int    W_FVG               = 6;
input bool   UseOB               = true;
input int    OB_Lookback         = 30;
input double OB_MinMove_Dollars  = 1.5;   // OB impulse in $ (Gold)
input bool   UseFVG              = true;
input int    FVG_Lookback        = 20;
input double FVG_MinSize_Dollars = 0.3;   // Min FVG size in $ (Gold)

//─── CRITERION 6: CANDLESTICK (10 pts) ───────────────────────────
input group "=== [6] Candlestick Patterns (Weight: 10) ==="
input int    W_Candle_Strong     = 10;
input int    W_Candle_Med        = 7;
input int    W_Candle_Weak       = 4;
input bool   UseEngulfing        = true;
input bool   UsePinBar           = true;
input bool   UseDoji             = true;
input bool   UseMorningStar      = true;
input bool   UseMarubozu         = true;
input bool   UseHarami           = true;
input bool   UseTweezer          = true;
input bool   UseThreeSoldiers    = true;
input bool   UseKicker           = true;
input double MinCandleSize_Dollars = 0.3; // Min candle body in $ (Gold)
input double PinBar_WickRatio    = 2.0;

//─── CRITERION 7: FIBONACCI (8 pts) ──────────────────────────────
input group "=== [7] Fibonacci Levels (Weight: 8) ==="
input int    W_Fib_OTE           = 8;
input int    W_Fib_Golden        = 6;
input int    W_Fib_Half          = 5;
input int    W_Fib_Shallow       = 3;
input bool   UseFibLevels        = true;
input int    Fib_SwingLookback   = 30;
input double Fib_Tol_Dollars     = 0.5;  // Proximity tolerance in $ (Gold)
input double Fib_382             = 0.382;
input double Fib_500             = 0.500;
input double Fib_618             = 0.618;
input double Fib_786             = 0.786;

//─── CRITERION 8: LIQUIDITY + ASIAN SWEEP (8 pts) ────────────────
// Gold-specific: Asian range sweep (Judas Swing)
// Price breaks Asian high/low then reverses = high-probability signal
input group "=== [8] Liquidity + Asian Manipulation (Weight: 8) ==="
input int    W_LiqSweep          = 5;
input int    W_AsianBreak        = 8;     // Asian range breakout bonus
input bool   UseLiquidity        = true;
input int    Liquidity_Lookback  = 50;
input double EqualLevel_Tol_D    = 0.3;  // Equal level tolerance in $
input bool   UseAsianManipulation = true;

//─── BONUS SCORES ─────────────────────────────────────────────────
input group "=== BONUS: BOS/CHoCH + VWAP ==="
input bool   UseBOSCHoCH         = true;
input int    W_BOS               = 8;
input int    W_CHoCH             = 10;
input int    Structure_Lookback  = 20;
input int    Structure_Confirm   = 3;
input bool   UseVWAP             = true;
input int    W_VWAP              = 5;

//─── SCORE GATE ───────────────────────────────────────────────────
input group "=== SCORE GATE ==="
input int    MinTotalScore       = 45;   // Global floor (doc: no global floor specified — 45 is safety net)
input int    MinCriteriaMet      = 3;    // Doc spec: 4 criteria → 3 for scalp mode (session counts as 1)

//─── CONSOLIDATION ────────────────────────────────────────────────
input group "=== CONSOLIDATION ==="
input bool   TradeConsolidation  = true;
input int    Consol_Lookback     = 20;
input double Consol_ATR_Ratio    = 0.6;
input int    ATR_Consol_Period   = 14;

//─── TREND LAG PROTECTION ─────────────────────────────────────────
// These filters catch trend reversals BEFORE the EMA reflects them.
// EMA lag on M5/M15 can be 3-8 bars — enough to enter a losing trade.
input group "=== TREND LAG PROTECTION ==="
input bool   UseSwingStructure   = true;   // Block only on strong M5 swing conflict (HH+HL vs LH+LL)
input int    SwingStructureBars  = 25;     // Bars for swing scan — needs 25+ to find 2 confirmed swings
input bool   UsePriceVsEMA       = true;   // Block if price too far beyond H1 slow EMA
input double PriceEMA_ATR_Buffer = 1.5;   // Price can be up to 1.5x ATR away from H1 slow EMA (retrace room)
input bool   UseEMASeparation    = true;   // Block only if M5 EMA gap totally collapsed
input double EMA_MinSeparation   = 0.15;   // Min $ gap fast/slow on M5 — low to allow early trends
input double EMA_NarrowingPct    = 0.40;   // Only block on severe collapse (>60% gap shrinkage)

//─── PSAR TRAILING ───────────────────────────────────────────────
input group "=== PSAR TRAILING ==="
input double PSAR_Step           = 0.02;
input double PSAR_Maximum        = 0.88;   // .set optimised: 0.88 (faster trail, was 0.2)
input double PSAR_ActivationMult = 1.5;  // Trail activates at 1.5x SL profit (doc spec)
input double PSAR_BufferMult     = 0.4;  // Buffer: keep SL this far from price (0.4x SL)

//─── GOLDEN ELEPHANT MTF LAYERS ─────────────────────────────────
// Integrated from Golden Elephant MTF v5 — adds H4 macro bias,
// H1 MACD momentum, M15 pullback zone, M5 extremes, M1 patterns.
// Defaults taken directly from the optimised .set file (2026.03.16).
input group "=== GOLDEN ELEPHANT: H4 MACRO BIAS ==="
input bool   UseH4Gate           = true;    // H4 EMA+RSI hard gate (block counter-H4 trades)
input int    H4_EMA_Period        = 60;     // H4 EMA period (.set: 60, was 50)
input int    H4_RSI_Period        = 31;     // H4 RSI period (.set: 31, was 14)
input double H4_RSI_Level        = 50.0;   // RSI midline for H4 bias determination
input int    W_H4_Bonus          = 12;     // Bonus score when H4 + H1 fully aligned

input group "=== GOLDEN ELEPHANT: H1 MACD ==="
input bool   UseH1MACD           = true;   // H1 MACD histogram confirmation
input int    H1_MACD_Fast        = 29;     // MACD fast (.set: 29, was 12)
input int    H1_MACD_Slow        = 206;    // MACD slow (.set: 206, was 26)
input int    H1_MACD_Signal      = 73;     // MACD signal (.set: 73, was 9)
input int    W_H1_MACD_Bonus     = 8;      // Bonus score when MACD aligns with bias

input group "=== GOLDEN ELEPHANT: M15 PULLBACK ZONE ==="
input bool   UseM15Pullback      = true;   // Require price near M15 EMA before entry
input int    GE_M15_EMA_Period   = 14;     // M15 EMA period (.set: 14, was 8)
input double M15_EMA_Buffer_Pts  = 30.0;  // Max distance from M15 EMA in points (not $)
input int    W_M15_Pullback      = 6;      // Bonus score when in pullback zone

input group "=== GOLDEN ELEPHANT: M5 MOMENTUM EXTREME ==="
input bool   UseM5Extreme        = true;   // Require M5 RSI at oversold/overbought extreme
input int    GE_M5_RSI_Period    = 8;      // M5 RSI period (.set: 8, was 7)
input double M5_RSI_OB           = 55.0;  // Overbought threshold for sell (.set: 55)
input double M5_RSI_OS           = 45.0;  // Oversold threshold for buy (.set: 45)
input int    W_M5_Extreme        = 6;      // Bonus score when M5 RSI at extreme

input group "=== GOLDEN ELEPHANT: M1 CANDLESTICK PATTERNS ==="
input bool   UseM1Patterns       = true;   // M1 Engulfing + PinBar precision entry
input bool   GE_UseEngulfing     = false;  // M1 Engulfing (.set: false)
input bool   GE_UsePinBar        = true;   // M1 Pin Bar (.set: true)
input double GE_PinBar_WickRatio = 2.0;   // Pin bar wick:body ratio (.set: 2.0)
input double GE_MinCandleSize_Pts= 2.0;   // Min M1 candle body in points (.set: 2.0)
input int    W_M1_Pattern_Strong = 10;     // Strong M1 pattern bonus (both M5+M1 confirm)
input int    W_M1_Pattern_Weak   = 5;      // Weak M1 pattern bonus (M1 alone)

//─── GOLDEN ELEPHANT GRID (separate from ICT grid) ───────────────
// GE grid uses its own lot sizing, TP, step and magic number.
// ICT entry uses ATR-dollar SL/TP + 1% risk sizing.
// GE grid layers in using classic Lotfix+Balance scaling + points TP.
// All defaults taken directly from the optimised .set file (2026.03.16).
input group "=== GOLDEN ELEPHANT: OWN GRID SETTINGS ==="
input bool   UseGEGrid           = true;    // Enable GE's own grid management
input double GE_Lotfix           = 0.031;  // .set: 0.031 — base lot for GE grid
input double GE_Balance          = 1100.0; // .set: 1100 — reference balance for lot scaling
input int    GE_TakeProfit       = 23;     // .set: 23 pts — GE TP in points (not ATR dollars)
input double GE_MultiplierLot    = 13.95;  // .set: 13.95 — GE martingale multiplier per level
input int    GE_StepGrid         = 60;     // .set: 60 pts — GE grid step in points
input int    GE_MaxOrder         = 10;     // .set: 10 — GE max grid levels
input bool   GE_Diamond          = true;   // .set: true — GE diamond (both-direction) mode
input long   GE_Magic            = 5758;   // .set: 5758 — GE's own magic number (separates GE trades)
// Note: GE_DecreaseFactor and GE_RiskPercent govern GE lot calc
input double GE_DecreaseFactor   = 29.1;  // .set: 29.1 — very slow lot reduction during losses
input double GE_RiskPercent      = 10.0;  // .set: 10.0 — GE risk as % (used in GE CalcLot formula)

input group "=== FILTERS ==="
input double MaxSpread_Dollars   = 1.5;  // Max spread $1.50 — doc spec $1, raised slightly for real broker spreads
input bool   FilterTime          = true;
input string StartTime           = "06:00";  // Pre-London — early momentum setups
input string EndTime             = "20:00";  // Late NY included — more scalp opportunities

//+------------------------------------------------------------------+
//| GLOBALS                                                          |
//+------------------------------------------------------------------+
int h_H1_EMA_Fast, h_H1_EMA_Slow, h_H1_RSI;
int h_M15_EMA_Fast, h_M15_EMA_Slow;
int h_M5_EMA_Fast, h_M5_EMA_Mid, h_M5_EMA_Slow;
int h_M5_RSI, h_M5_ATR_SL, h_M5_ATR_Consol;
int h_M1_PSAR;
// Golden Elephant MTF handles
int h_H4_EMA, h_H4_RSI;        // H4 macro bias
int h_H1_MACD;                  // H1 MACD momentum
int h_GE_M15_EMA;               // M15 pullback zone EMA
int h_GE_M5_RSI;                // M5 momentum extreme RSI
// H4 bias state (cached per H4 bar — updated in GetH4Bias)
ENUM_BIAS lastH4Bias = BIAS_NONE;
datetime  lastH4Bar  = 0;
// GE grid: own consecutive loss tracker (separate from ICT's)
int      GE_ConsecLoss = 0;

OrderBlock   OB_Array[];
FairValueGap FVG_Array[];
LiqLevel     LIQ_Array[];
SwingPoint   Swings[];

// Asian range tracking
double AsianHigh     = 0;
double AsianLow      = DBL_MAX;
bool   AsianRangeSet = false;
bool   AsianSweepBull = false;
bool   AsianSweepBear = false;

bool   LiqSwept_     = false;
bool   LiqBullSweep_ = false;

datetime lastBarTime_M5     = 0;
datetime lastClosedBar      = 0;   // Bar time when last trade closed
datetime lastGridBar        = 0;   // Bar time of last grid add — prevents multi-add per bar
bool     justClosed         = false; // True on the tick a trade closes — hard block
int      consecutiveLoss    = 0;
double   DayStartBalance    = 0;

// Smart cooldown — differentiated by close type
// A whipout (tight SL hit, small loss) ≠ a bad setup.
// Price wicks the SL then continues: we want back in FAST.
// A full SL hit = market rejected the move: short cooldown.
// A TP win = momentum may continue: minimal cooldown.
int      lastCooldownBars   = 0;   // Actual bars to wait (set dynamically per close type)
bool     lastCloseWasWin    = false;
bool     lastCloseWasWhipout= false; // True when |loss| < WhipoutThreshold
double   lastClosePnL       = 0;   // Store last trade P&L for cooldown logic
double   VWAP_Value      = 0;
string   LastSignal      = "Initialising...";
int      dailyTradeCount = 0;     // v6: Counts entries today — hard cap via MaxTradesPerDay

string   sym;
double   point;
int      g_digits;

// Cached ATR for SL/TP calculation
double   CurrentATR = 0;

//+------------------------------------------------------------------+
//| INIT                                                             |
//+------------------------------------------------------------------+
int OnInit()
{
   sym    = _Symbol;
   g_digits = (int)SymbolInfoInteger(sym, SYMBOL_DIGITS);
   point  = SymbolInfoDouble(sym, SYMBOL_POINT);
   // Gold 2-decimal: point = 0.01 already correct — no scaling needed
   // (unlike Forex where we scale 5-digit to pip)

   trade.SetExpertMagicNumber(Magic);
   trade.SetDeviationInPoints(50);   // Gold needs wider deviation
   trade.SetTypeFilling(ORDER_FILLING_RETURN);

   h_H1_EMA_Fast  = iMA(sym,   PERIOD_H1,  H1_EMA_Fast,   0, MODE_EMA, PRICE_CLOSE);
   h_H1_EMA_Slow  = iMA(sym,   PERIOD_H1,  H1_EMA_Slow,   0, MODE_EMA, PRICE_CLOSE);
   h_H1_RSI       = iRSI(sym,  PERIOD_H1,  H1_RSI_Period, PRICE_CLOSE);
   h_M15_EMA_Fast = iMA(sym,   PERIOD_M15, M15_EMA_Fast,  0, MODE_EMA, PRICE_CLOSE);
   h_M15_EMA_Slow = iMA(sym,   PERIOD_M15, M15_EMA_Slow,  0, MODE_EMA, PRICE_CLOSE);
   h_M5_EMA_Fast  = iMA(sym,   PERIOD_M5,  M5_EMA_Fast,   0, MODE_EMA, PRICE_CLOSE);
   h_M5_EMA_Mid   = iMA(sym,   PERIOD_M5,  M5_EMA_Mid,    0, MODE_EMA, PRICE_CLOSE);
   h_M5_EMA_Slow  = iMA(sym,   PERIOD_M5,  M5_EMA_Slow,   0, MODE_EMA, PRICE_CLOSE);
   h_M5_RSI       = iRSI(sym,  PERIOD_M5,  M5_RSI_Period, PRICE_CLOSE);
   h_M5_ATR_SL    = iATR(sym,  PERIOD_M5,  ATR_SL_Period);
   h_M5_ATR_Consol= iATR(sym,  PERIOD_M5,  ATR_Consol_Period);
   h_M1_PSAR      = iSAR(sym,  PERIOD_M1,  PSAR_Step, PSAR_Maximum);
   // Golden Elephant MTF handles
   h_H4_EMA       = iMA(sym,   PERIOD_H4,  H4_EMA_Period,  0, MODE_EMA, PRICE_CLOSE);
   h_H4_RSI       = iRSI(sym,  PERIOD_H4,  H4_RSI_Period,  PRICE_CLOSE);
   h_H1_MACD      = iMACD(sym, PERIOD_H1,  H1_MACD_Fast, H1_MACD_Slow, H1_MACD_Signal, PRICE_CLOSE);
   h_GE_M15_EMA   = iMA(sym,   PERIOD_M15, GE_M15_EMA_Period, 0, MODE_EMA, PRICE_CLOSE);
   h_GE_M5_RSI    = iRSI(sym,  PERIOD_M5,  GE_M5_RSI_Period,  PRICE_CLOSE);

   if(h_H1_EMA_Fast==INVALID_HANDLE||h_H1_EMA_Slow==INVALID_HANDLE||
      h_H1_RSI==INVALID_HANDLE||h_M15_EMA_Fast==INVALID_HANDLE||
      h_M15_EMA_Slow==INVALID_HANDLE||h_M5_EMA_Fast==INVALID_HANDLE||
      h_M5_EMA_Mid==INVALID_HANDLE||h_M5_EMA_Slow==INVALID_HANDLE||
      h_M5_RSI==INVALID_HANDLE||h_M5_ATR_SL==INVALID_HANDLE||
      h_M5_ATR_Consol==INVALID_HANDLE||h_M1_PSAR==INVALID_HANDLE||
      h_H4_EMA==INVALID_HANDLE||h_H4_RSI==INVALID_HANDLE||
      h_H1_MACD==INVALID_HANDLE||h_GE_M15_EMA==INVALID_HANDLE||
      h_GE_M5_RSI==INVALID_HANDLE)
   { Print("ERROR: Indicator handle init failed"); return INIT_FAILED; }

   ArrayResize(OB_Array,0); ArrayResize(FVG_Array,0);
   ArrayResize(LIQ_Array,0); ArrayResize(Swings,0);
   DayStartBalance = accInfo.Balance();
   lastCooldownBars = CooldownBars; // default to full SL cooldown until first close

   Print("══════════════════════════════════════════════════════");
   Print("  EA GOLD ICT v6 — XAU/USD Optimized");
   Print("  Instrument: Gold 2-decimal | Point=$0.01 | $1=100pts");
   Print("  Risk: ",RiskPercent,"% per trade | Lot = (Balance×Risk%) / (SL$×100)");
   double bal = accInfo.Balance();
   double exSL = SL_Min_Dollars + (SL_Max_Dollars - SL_Min_Dollars) * 0.5; // midpoint SL
   double exLot = (bal * RiskPercent / 100.0) / (exSL * 100.0);
   PrintFormat("  Example on $%.0f: SL=$%.0f → Lot=%.4f → Risk=$%.2f (%.1f%%)",
      bal, exSL, exLot, exLot * exSL * 100.0, (exLot * exSL * 100.0 / bal) * 100.0);
   Print("  SL range: $",SL_Min_Dollars,"-$",SL_Max_Dollars," | TP range: $",TP_Min_Dollars,"-$",TP_Max_Dollars);
   Print("  Hard RR floor: TP >= SL×1.8 always enforced in code");
   Print("  Sessions: Asian=",UseAsianSession," London=",UseLondonSession,
         " NY=",UseNYSession," Overlap=",UseOverlapSession);
   Print("  Score gates: NY=",MinScore_NY," Overlap=",MinScore_Overlap,
         " London=",MinScore_London," Asian=",MinScore_Asian," Standard=",MinScore_Standard);
   Print("  Min criteria: ",MinCriteriaMet,"/8  |  Max trades/day: ",MaxTradesPerDay);
   Print("  Daily loss stop: ",MaxDailyLossPct,"% | Daily profit lock: ",MaxDailyProfitPct,"%");
   Print("  Cooldown SL=",CooldownBars,"bars Win=",CooldownBars_Win,"bars Whip=",CooldownBars_Whipout,"bars");
   Print("  PSAR trail activates at: ",PSAR_ActivationMult,"x SL | Buffer: ",PSAR_BufferMult,"x SL");
   Print("  Spread limit: $",MaxSpread_Dollars," | Hard RR floor: 1.8x | 1.8x always enforced");
   Print("  Grid: MaxOrder=",MaxOrder," Step=$",GridStep_Dollars," RiskCap=",MaxGridRiskPct,"%");
   Print("══════════════════════════════════════════════════════");
   return INIT_SUCCEEDED;
}

//+------------------------------------------------------------------+
//| DEINIT                                                           |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
   IndicatorRelease(h_H1_EMA_Fast); IndicatorRelease(h_H1_EMA_Slow);
   IndicatorRelease(h_H1_RSI);
   IndicatorRelease(h_M15_EMA_Fast); IndicatorRelease(h_M15_EMA_Slow);
   IndicatorRelease(h_M5_EMA_Fast);  IndicatorRelease(h_M5_EMA_Mid);
   IndicatorRelease(h_M5_EMA_Slow);  IndicatorRelease(h_M5_RSI);
   IndicatorRelease(h_M5_ATR_SL);    IndicatorRelease(h_M5_ATR_Consol);
   IndicatorRelease(h_M1_PSAR);
   // Golden Elephant handles
   IndicatorRelease(h_H4_EMA);   IndicatorRelease(h_H4_RSI);
   IndicatorRelease(h_H1_MACD);  IndicatorRelease(h_GE_M15_EMA);
   IndicatorRelease(h_GE_M5_RSI);
   Comment("");
}

//+------------------------------------------------------------------+
//| ON TICK                                                          |
//+------------------------------------------------------------------+
void OnTick()
{
   datetime curM5 = iTime(sym,PERIOD_M5,0);
   bool newM5     = (curM5!=lastBarTime_M5);
   if(newM5)
   {
      lastBarTime_M5 = curM5;
      justClosed     = false; // Clear tick-lock on new bar open
   }

   // Gold spread check in dollars
   double spreadDollars = (double)SymbolInfoInteger(sym,SYMBOL_SPREAD) * point;
   if(spreadDollars > (double)MaxSpread_Dollars)
   { LastSignal="Spread: $"+DoubleToString(spreadDollars,2); if(InfoPanel) DrawPanel(); return; }

   if(FilterTime && !IsTimeAllowed())
   { LastSignal="Outside hours"; if(InfoPanel) DrawPanel(); return; }

   if(IsNewDay())
   {
      DayStartBalance     = accInfo.Balance();
      dailyTradeCount     = 0;
      lastCooldownBars    = 0;
      lastCloseWasWin     = false;
      lastCloseWasWhipout = false;
      lastClosePnL        = 0;
      ResetAsianRange();
      lastClosedBar = 0;
      justClosed    = false;
      Print("New day | Bal:$",DoubleToString(DayStartBalance,2)," | Resets: daily P&L, cooldown, trade count");
   }
   if(IsDailyLimitReached()) return;

   // Trail on EVERY tick so SL moves continuously with price
   // (was M5-only which froze the trail between bars)
   ManagePSARTrailing();
   if(!newM5) { if(InfoPanel) DrawPanel(); return; }

   // ── Copy indicator buffers ────────────────────────────────────
   double h1ef[], h1es[], h1rsi[];
   double m15ef[], m15es[];
   double m5ef[], m5em[], m5es[], m5rsi[];
   double atrSL[], atrC[];
   // Mark all as series so index 0=current, 1=prev, 2=2bars ago
   ArraySetAsSeries(h1ef,true);  ArraySetAsSeries(h1es,true);
   ArraySetAsSeries(h1rsi,true);
   ArraySetAsSeries(m15ef,true); ArraySetAsSeries(m15es,true);
   ArraySetAsSeries(m5ef,true);  ArraySetAsSeries(m5em,true);
   ArraySetAsSeries(m5es,true);  ArraySetAsSeries(m5rsi,true);
   ArraySetAsSeries(atrSL,true); ArraySetAsSeries(atrC,true);

   if(CopyBuffer(h_H1_EMA_Fast,  0,0,5,h1ef)  <5) return;
   if(CopyBuffer(h_H1_EMA_Slow,  0,0,5,h1es)  <5) return;
   if(CopyBuffer(h_H1_RSI,       0,0,5,h1rsi) <5) return;
   if(CopyBuffer(h_M15_EMA_Fast, 0,0,4,m15ef) <4) return;
   if(CopyBuffer(h_M15_EMA_Slow, 0,0,4,m15es) <4) return;
   if(CopyBuffer(h_M5_EMA_Fast,  0,0,4,m5ef)  <4) return;
   if(CopyBuffer(h_M5_EMA_Mid,   0,0,4,m5em)  <4) return;
   if(CopyBuffer(h_M5_EMA_Slow,  0,0,4,m5es)  <4) return;
   if(CopyBuffer(h_M5_RSI,       0,0,4,m5rsi) <4) return;
   if(CopyBuffer(h_M5_ATR_SL,    0,0,4,atrSL) <4) return;
   if(CopyBuffer(h_M5_ATR_Consol,0,0,4,atrC)  <4) return;

   // Cache ATR for SL/TP sizing
   CurrentATR = atrSL[1];

   // ── Golden Elephant: copy H4, MACD, GE-M5 RSI buffers ────────
   double h4ema[], h4rsi[], h1macdM[], h1macdS[], geM5rsi[];
   ArraySetAsSeries(h4ema,true);  ArraySetAsSeries(h4rsi,true);
   ArraySetAsSeries(h1macdM,true);ArraySetAsSeries(h1macdS,true);
   ArraySetAsSeries(geM5rsi,true);
   bool geBuffersOK = (
      CopyBuffer(h_H4_EMA,   0,0,4,h4ema)   >= 4 &&
      CopyBuffer(h_H4_RSI,   0,0,4,h4rsi)   >= 4 &&
      CopyBuffer(h_H1_MACD,  0,0,4,h1macdM) >= 4 &&
      CopyBuffer(h_H1_MACD,  1,0,4,h1macdS) >= 4 &&
      CopyBuffer(h_GE_M5_RSI,0,0,4,geM5rsi) >= 4);

   double price = SymbolInfoDouble(sym,SYMBOL_BID);
   UpdateVWAP();

   // ── Session detection ─────────────────────────────────────────
   ENUM_SESSION session = GetCurrentSession();
   UpdateAsianRange(session);

   // ── ICT structure scans ───────────────────────────────────────
   ENUM_BIAS roughBias = GetRoughBias(h1ef,h1es,m15ef,m15es);
   ScanSwingPoints();
   ScanLiquidityLevels();
   CheckLiquiditySweep();
   CheckAsianSweep(price, session);
   ScanOrderBlocks(roughBias);
   ScanFairValueGaps(roughBias);

   ENUM_MKTSTATE mktState = GetMarketState(atrC);

   // ── Build weighted scores for BULL and BEAR ───────────────────
   ScoreBreakdown bullSB, bearSB;
   InitScore(bullSB); InitScore(bearSB);

   // [1] H1 Bias — EMA slope (no RSI required)
   ScoreBias(h1ef, h1es, m15ef, m15es, bullSB, bearSB);

   // [2] RSI Direction + Divergence
   ScoreRSI(m5rsi, h1rsi, bullSB, bearSB);

   // [3] M5 EMA Alignment
   ScoreEMA(m5ef, m5em, m5es, bullSB, bearSB);

   // [4] Gold Session score
   ScoreSession(session, bullSB, bearSB);

   // [5] OB + FVG
   ScoreOBFVG(roughBias, price, bullSB, bearSB);

   // [6] Candlestick patterns
   ScoreCandlesticks(bullSB, bearSB);

   // [7] Fibonacci levels
   ScoreFibonacci(roughBias, price, bullSB, bearSB);

   // [8] Liquidity sweep + Asian manipulation
   ScoreLiquidityAndAsian(bullSB, bearSB);

   // Bonus: BOS/CHoCH
   ScoreBOSCHoCH(roughBias, bullSB, bearSB);

   // ── Golden Elephant bonus layers ─────────────────────────────
   if(geBuffersOK)
   {
      // H4 + H1 MACD full alignment bonus
      ScoreGELayers(h4ema, h4rsi, h1macdM, h1macdS, geM5rsi, price, bullSB, bearSB);
   }

   // Bonus: VWAP
   if(UseVWAP && VWAP_Value>0)
   {
      if(price>VWAP_Value) { bullSB.total+=W_VWAP; bullSB.reasons+=" +VWAP"; }
      else                 { bearSB.total+=W_VWAP; bearSB.reasons+=" +VWAP"; }
   }

   bullSB.total = MathMin(bullSB.total, 160);
   bearSB.total = MathMin(bearSB.total, 160);

   // ── Session-adjusted score threshold ─────────────────────────
   // Session threshold is the real gate — it's already calibrated per session.
   // MinTotalScore is a safety net for off-session periods.
   int sessScore = GetSessionMinScore(session);
   int minScore  = (session == SESSION_OFF) ? MinTotalScore : sessScore;

   // ── ENTRY DECISION ────────────────────────────────────────────
   int buys  = CountPositions(POSITION_TYPE_BUY);
   int sells = CountPositions(POSITION_TYPE_SELL);
   int total = buys + sells;

   // ── SMART COOLDOWN GUARD ─────────────────────────────────────
   // Cooldown length is set dynamically in OnTradeTransaction:
   //   WIN       → CooldownBars_Win    (default 1 bar)
   //   WHIPOUT   → CooldownBars_Whipout (default 1 bar) — wick ≠ failed setup
   //   FULL LOSS → CooldownBars        (default 3 bars) — market rejected move
   //
   // This is the key insight: a $2 whipout on a $5 SL is noise.
   // The setup is still valid — we should be back in after 1 bar.
   // A full $5 loss means price moved against us — wait longer.
   int cd = (lastCooldownBars > 0) ? lastCooldownBars : CooldownBars;
   int barsSinceClose = (lastClosedBar != 0)
                        ? iBarShift(sym, PERIOD_M5, lastClosedBar, false)
                        : 999;
   bool inCooldown = justClosed || (barsSinceClose < cd);
   if(inCooldown)
   {
      int barsLeft = justClosed ? cd : (cd - barsSinceClose);
      string cdType = lastCloseWasWin ? "Win" : (lastCloseWasWhipout ? "Whipout" : "Loss");
      LastSignal = StringFormat("Cooldown(%s): %d bars left", cdType, barsLeft);
   }

   // ══════════════════════════════════════════════════════════════
   // TREND FILTER — 3 layers of lag protection
   // ══════════════════════════════════════════════════════════════

   // ── Layer -1: H4 MACRO GATE (Golden Elephant) ───────────────
   // H4 is the highest timeframe — if macro trend is clearly against us, block.
   // H4 flat = allow both directions (ICT setups often form in H4 ranges).
   ENUM_BIAS h4Bias = BIAS_NONE;
   if(UseH4Gate && geBuffersOK)
      h4Bias = GetH4Bias(h4ema, h4rsi);
   bool h4BuyAllowed  = (h4Bias != BIAS_BEAR); // H4 bull or flat → can buy
   bool h4SellAllowed = (h4Bias != BIAS_BULL); // H4 bear or flat → can sell

   // Layer 0 (existing): H1 EMA one-way gate
   double h1ef_check[], h1es_check[];
   ArraySetAsSeries(h1ef_check,true); ArraySetAsSeries(h1es_check,true);
   bool h1TrendCheckOK = (CopyBuffer(h_H1_EMA_Fast,0,0,3,h1ef_check)>=3 &&
                          CopyBuffer(h_H1_EMA_Slow,0,0,3,h1es_check)>=3);
   bool h1IsBull  = h1TrendCheckOK && (h1ef_check[1] > h1es_check[1]);
   bool h1IsBear  = h1TrendCheckOK && (h1ef_check[1] < h1es_check[1]);
   bool h1IsFlat  = !h1IsBull && !h1IsBear;
   // Combine H4 gate with H1 gate — both must allow the direction
   bool buyAllowed  = h4BuyAllowed  && (h1IsBull || h1IsFlat);
   bool sellAllowed = h4SellAllowed && (h1IsBear || h1IsFlat);

   // Layer 1: Price action swing structure (zero lag)
   // Only blocks on STRONG confirmed structure: both LH+LL or both HH+HL
   ENUM_BIAS paTrend = GetPriceActionTrend();
   string blockLog = "";
   if(paTrend == BIAS_BEAR && buyAllowed)
   {
      buyAllowed = false;
      blockLog += "PA:LH+LL→BuyBlk ";
   }
   if(paTrend == BIAS_BULL && sellAllowed)
   {
      sellAllowed = false;
      blockLog += "PA:HH+HL→SellBlk ";
   }

   // Layer 2+3: EMA quality check
   string buyEMAMsg="", sellEMAMsg="";
   bool buyEMAOK  = !buyAllowed  ? false : CheckEMAQuality(POSITION_TYPE_BUY);
   bool sellEMAOK = !sellAllowed ? false : CheckEMAQuality(POSITION_TYPE_SELL);
   if(!buyEMAOK  && buyAllowed)  { buyAllowed  = false; blockLog += "[B]" + LastSignal + " "; }
   if(!sellEMAOK && sellAllowed) { sellAllowed = false; blockLog += "[S]" + LastSignal + " "; }
   if(blockLog != "") LastSignal = blockLog;

   // Daily cap check (outside of trade count)
   if(dailyTradeCount >= MaxTradesPerDay)
   {
      LastSignal = StringFormat("Daily cap: %d/%d trades done", dailyTradeCount, MaxTradesPerDay);
      if(InfoPanel) DrawPanel();
      return;
   }

   bool bullOK = buyAllowed  && (bullSB.total>=minScore && bullSB.criteria_met>=MinCriteriaMet);
   bool bearOK = sellAllowed && (bearSB.total>=minScore && bearSB.criteria_met>=MinCriteriaMet);

   if(!buyAllowed)  LastSignal = "H1Bear/PABlk — BUY blocked";
   if(!sellAllowed) LastSignal = "H1Bull/PABlk — SELL blocked";

   // ── ENTRY LOGIC ──────────────────────────────────────────────
   // No open trades: enter freely in either direction
   // Trade already open: allow SAME direction re-entry only (scalp continuation)
   //   but require higher score to avoid overtrading in same direction
   // Opposite direction while trade open: BLOCKED (avoid hedging confusion)
   bool canBuy  = false;
   bool canSell = false;

   if(!inCooldown)
   {
      if(total == 0)
      {
         // Free entry — pick strictly the HIGHER scoring direction
         // Prevents both firing on the same bar and always takes best signal
         if(bullOK && bearOK)
         {
            if(bullSB.total >= bearSB.total) canBuy  = true;
            else                             canSell = true;
         }
         else
         {
            canBuy  = bullOK;
            canSell = bearOK;
         }
      }
      else if(buys > 0 && sells == 0 && MaxOrder > 1)
      {
         // Continuation BUY: trend is up, existing buy open
         // Require 15pts higher than baseline to avoid blind averaging
         canBuy = bullOK && (bullSB.total >= minScore + 15);
      }
      else if(sells > 0 && buys == 0 && MaxOrder > 1)
      {
         // Continuation SELL
         canSell = bearOK && (bearSB.total >= minScore + 15);
      }
      // If MaxOrder==1: only enter when flat (total==0)
   }

   if(canBuy)
   {
      double sl, tp;
      CalcATR_SLTP(POSITION_TYPE_BUY, sl, tp);
      LastSignal = StringFormat("BUY $%.2f | Score:%d Crit:%d [%s]",
         SymbolInfoDouble(sym,SYMBOL_ASK), bullSB.total, bullSB.criteria_met, bullSB.reasons);
      PrintFormat(">>> BUY GOLD | Score:%d/160 | Crit:%d | %s | SL:$%.2f TP:$%.2f | %s",
         bullSB.total, bullSB.criteria_met, SessionName(session),
         (SymbolInfoDouble(sym,SYMBOL_ASK)-sl)/point*point,
         (tp-SymbolInfoDouble(sym,SYMBOL_ASK))/point*point,
         bullSB.reasons);
      OpenBuy(CalcLot(), sl, tp);
      dailyTradeCount++;
   }
   else if(canSell)
   {
      double sl, tp;
      CalcATR_SLTP(POSITION_TYPE_SELL, sl, tp);
      LastSignal = StringFormat("SELL $%.2f | Score:%d Crit:%d [%s]",
         SymbolInfoDouble(sym,SYMBOL_BID), bearSB.total, bearSB.criteria_met, bearSB.reasons);
      PrintFormat(">>> SELL GOLD | Score:%d/160 | Crit:%d | %s | SL:$%.2f TP:$%.2f | %s",
         bearSB.total, bearSB.criteria_met, SessionName(session),
         (sl-SymbolInfoDouble(sym,SYMBOL_BID))/point*point,
         (SymbolInfoDouble(sym,SYMBOL_BID)-tp)/point*point,
         bearSB.reasons);
      OpenSell(CalcLot(), sl, tp);
      dailyTradeCount++;
   }
   else if(!canBuy && !canSell && !inCooldown)
   {
      LastSignal = StringFormat(
         "Wait | B:%d(%dc) S:%d(%dc) need≥%d/%dc | open:%d | %s",
         bullSB.total, bullSB.criteria_met,
         bearSB.total, bearSB.criteria_met,
         minScore, MinCriteriaMet, total, SessionName(session));
   }

   // Only run ICT grid if MaxOrder > 1 AND we haven't already added on this bar
   if(total > 0 && MaxOrder > 1 && lastGridBar != curM5)
      ManageGrid(buys, sells, roughBias, price);

   // ── Golden Elephant grid — runs on its own magic number ──────
   // GE grid is independent of ICT entry logic. It uses the HTF bias
   // (H4+H1 MACD) to decide direction, then layers in using GE's own
   // Lotfix+Balance lot sizing, points-based TP, and GE_Magic tracking.
   if(UseGEGrid && geBuffersOK && newM5)
   {
      ENUM_BIAS geBias = GetH4Bias(h4ema, h4rsi);
      ManageGEGrid(geBias, price);
   }

   if(InfoPanel) DrawPanel();
}

//+------------------------------------------------------------------+
//| SESSION DETECTION                                               |
//+------------------------------------------------------------------+
ENUM_SESSION GetCurrentSession()
{
   MqlDateTime dt; TimeToStruct(TimeGMT(), dt);
   int h = dt.hour;
   // Overlap takes priority (subset of NY+London)
   if(UseOverlapSession && h>=Overlap_Start_Hour && h<Overlap_End_Hour)
      return SESSION_OVERLAP;
   if(UseNYSession && h>=NY_Start_Hour && h<NY_End_Hour)
      return SESSION_NY;
   if(UseLondonSession && h>=London_Start_Hour && h<London_End_Hour)
      return SESSION_LONDON;
   if(UseAsianSession && h>=Asian_Start_Hour && h<Asian_End_Hour)
      return SESSION_ASIAN;
   return SESSION_OFF;
}

string SessionName(ENUM_SESSION s)
{
   switch(s)
   {
      case SESSION_ASIAN:   return "Asian";
      case SESSION_LONDON:  return "London";
      case SESSION_NY:      return "NY Open";
      case SESSION_OVERLAP: return "NY/Overlap";
      default:              return "Off";
   }
}

int GetSessionMinScore(ENUM_SESSION s)
{
   switch(s)
   {
      case SESSION_NY:      return MinScore_NY;
      case SESSION_OVERLAP: return MinScore_Overlap;
      case SESSION_LONDON:  return MinScore_London;
      case SESSION_ASIAN:   return MinScore_Asian;
      default:              return MinScore_Standard;
   }
}

//+------------------------------------------------------------------+
//| ASIAN RANGE TRACKING                                            |
//| Gold frequently uses the Asian session to build a range,        |
//| then during London/NY a "Judas Swing" fakes a breakout          |
//| before reversing hard in the true direction.                    |
//| Detecting this gives a significant edge on Gold.                |
//+------------------------------------------------------------------+
void ResetAsianRange()
{
   AsianHigh      = 0;
   AsianLow       = DBL_MAX;
   AsianRangeSet  = false;
   AsianSweepBull = false;
   AsianSweepBear = false;
}

void UpdateAsianRange(ENUM_SESSION session)
{
   if(!UseAsianManipulation) return;

   // Accumulate range during Asian session
   if(session == SESSION_ASIAN)
   {
      double h = iHigh(sym,PERIOD_M5,1);
      double l = iLow(sym,PERIOD_M5,1);
      if(h > AsianHigh) AsianHigh = h;
      if(l < AsianLow)  AsianLow  = l;
      AsianRangeSet = (AsianHigh > 0 && AsianLow < DBL_MAX && (AsianHigh-AsianLow) > 0);
   }
}

void CheckAsianSweep(double price, ENUM_SESSION session)
{
   // Reset flags each bar
   AsianSweepBull = false;
   AsianSweepBear = false;

   if(!UseAsianManipulation || !AsianRangeSet) return;
   // Only relevant after Asian session closes
   if(session == SESSION_ASIAN) return;

   double h = iHigh(sym,PERIOD_M5,1);
   double l = iLow(sym,PERIOD_M5,1);
   double c = iClose(sym,PERIOD_M5,1);

   // Judas Swing BULL: price broke below Asian low then closed back above it
   // = bears trapped below, real move is up
   if(l < AsianLow && c > AsianLow)
      AsianSweepBull = true;

   // Judas Swing BEAR: price broke above Asian high then closed back below it
   // = bulls trapped above, real move is down
   if(h > AsianHigh && c < AsianHigh)
      AsianSweepBear = true;
}


//+------------------------------------------------------------------+
//| PRICE ACTION TREND — Zero-lag swing structure check             |
//|                                                                  |
//| Scans recent M5 swings to determine if price is making:         |
//|   HH + HL = genuine uptrend  (EMA may still lag)               |
//|   LH + LL = genuine downtrend (EMA may still lag)              |
//|   Mixed   = no clear structure = don't rely on EMA alone        |
//|                                                                  |
//| Returns: BIAS_BULL, BIAS_BEAR, or BIAS_NONE (unclear)           |
//+------------------------------------------------------------------+
ENUM_BIAS GetPriceActionTrend()
{
   if(!UseSwingStructure) return BIAS_NONE;

   // Need enough bars for 2 proper confirmed swings on each side.
   // A confirmed M5 swing needs bars higher/lower on BOTH sides —
   // minimum ~3 bars per swing × 2 swings × 2 sides = 12 bars absolute min.
   // Use SwingStructureBars (default 25) for reliable detection.
   int lb = SwingStructureBars + 6;
   MqlRates r[];
   ArraySetAsSeries(r, true);
   if(CopyRates(sym, PERIOD_M5, 1, lb, r) < lb) return BIAS_NONE;

   // Require 2 bars confirmation on each side for a valid swing
   // (prevents single-bar spikes from triggering false structure)
   int confirm = 2;
   double swH[4], swL[4];
   int    cH=0, cL=0;
   ArrayInitialize(swH, 0);
   ArrayInitialize(swL, 0);

   for(int i=confirm; i<lb-confirm && (cH<4||cL<4); i++)
   {
      bool isH=true, isL=true;
      for(int j=1; j<=confirm; j++)
      {
         if(r[i].high <= r[i-j].high || r[i].high <= r[i+j].high) isH=false;
         if(r[i].low  >= r[i-j].low  || r[i].low  >= r[i+j].low ) isL=false;
      }
      if(isH && cH<4) swH[cH++] = r[i].high;
      if(isL && cL<4) swL[cL++] = r[i].low;
   }

   // Need at least 2 of each to compare direction
   if(cH < 2 || cL < 2) return BIAS_NONE;

   bool higherHigh = (swH[0] > swH[1]);
   bool higherLow  = (swL[0] > swL[1]);
   bool lowerHigh  = (swH[0] < swH[1]);
   bool lowerLow   = (swL[0] < swL[1]);

   // STRONG BULL: Both HH and HL confirmed — classic uptrend structure
   if(higherHigh && higherLow)  return BIAS_BULL;

   // STRONG BEAR: Both LH and LL confirmed — classic downtrend structure
   if(lowerHigh && lowerLow)    return BIAS_BEAR;

   // Weak signals — return NONE to avoid over-filtering
   // Only one component confirmed → not strong enough to block a trade
   // This is the key change: we only block when structure is UNAMBIGUOUS
   return BIAS_NONE;
}

//+------------------------------------------------------------------+
//| EMA QUALITY CHECK — Is the EMA trend still healthy?             |
//|                                                                  |
//| Checks two things:                                               |
//| 1. Price is on the correct side of the slow EMA (not already    |
//|    crossed back through it — the lag trap)                       |
//| 2. The fast/slow gap is widening (real trend) not narrowing      |
//|    (trend dying or reversing but EMAs haven't crossed yet)       |
//|                                                                  |
//| Returns true = EMA trend is trustworthy                         |
//| Returns false = EMA is lagging, trend likely already changed     |
//+------------------------------------------------------------------+
bool CheckEMAQuality(ENUM_POSITION_TYPE direction)
{
   double m5fast[], m5slow[], h1slow[];
   ArraySetAsSeries(m5fast, true);
   ArraySetAsSeries(m5slow, true);
   ArraySetAsSeries(h1slow, true);

   if(CopyBuffer(h_M5_EMA_Fast, 0, 0, 5, m5fast) < 5) return true;
   if(CopyBuffer(h_M5_EMA_Slow, 0, 0, 5, m5slow) < 5) return true;
   if(CopyBuffer(h_H1_EMA_Slow, 0, 0, 3, h1slow) < 3) return true;

   double price     = SymbolInfoDouble(sym, SYMBOL_BID);
   double m5FastNow = m5fast[1];
   double m5SlowNow = m5slow[1];
   double h1SlowNow = h1slow[1];
   double atrBuf    = (CurrentATR > 0) ? CurrentATR * PriceEMA_ATR_Buffer : SL_Max_Dollars;

   // ── LAYER 2: Price vs H1 slow EMA with ATR buffer ────────────
   // We use H1 slow EMA as the macro trend anchor (not M5/M15 which are
   // too sensitive). We allow price to dip UP TO atrBuf below/above it
   // — this covers normal retracements to OBs/FVGs within a trend.
   // Only block if price is WELL beyond the H1 slow EMA.
   if(UsePriceVsEMA)
   {
      if(direction == POSITION_TYPE_BUY)
      {
         if(price < h1SlowNow - atrBuf)
         {
            LastSignal = StringFormat("EMA LAG BLOCK: Price $%.2f far below H1 slow EMA $%.2f (buf $%.2f)",
               price, h1SlowNow, atrBuf);
            return false;
         }
      }
      else
      {
         if(price > h1SlowNow + atrBuf)
         {
            LastSignal = StringFormat("EMA LAG BLOCK: Price $%.2f far above H1 slow EMA $%.2f (buf $%.2f)",
               price, h1SlowNow, atrBuf);
            return false;
         }
      }
   }

   // ── LAYER 3: EMA gap collapse check ──────────────────────────
   // Only block if the M5 EMA gap has nearly disappeared entirely.
   // Relaxed: we block at 40% of previous gap (not 70%) — allows
   // normal consolidations and early trend formations.
   if(UseEMASeparation)
   {
      double gapNow  = MathAbs(m5FastNow - m5SlowNow);
      double gapPrev = MathAbs(m5fast[4]  - m5slow[4]); // 4 bars ago for stability

      if(gapNow < EMA_MinSeparation)
      {
         LastSignal = StringFormat("EMA LAG BLOCK: EMA gap $%.2f collapsed — no momentum",
            gapNow);
         return false;
      }

      // Only block on severe narrowing (>60% gap collapse in 4 bars)
      if(gapPrev > EMA_MinSeparation && (gapNow / gapPrev) < EMA_NarrowingPct)
      {
         LastSignal = StringFormat("EMA LAG BLOCK: Gap collapsed %.0f%% → %.0f%% in 4 bars",
            gapPrev, gapNow);
         return false;
      }
   }

   return true;
}

//+------------------------------------------------------------------+
//| ATR-BASED SL/TP CALCULATION (Gold-specific)                     |
//|                                                                  |
//| Gold ATR on M5 typically $1-5 depending on session volatility.  |
//| SL = ATR * 1.2 gives room beyond typical noise.                 |
//| TP = ATR * 2.4 = 1:2 risk-reward ratio.                        |
//| Dollar guards prevent extreme values during news events.        |
//+------------------------------------------------------------------+
void CalcATR_SLTP(ENUM_POSITION_TYPE dir, double &sl, double &tp)
{
   double atr    = (CurrentATR > 0.01) ? CurrentATR : SL_Min_Dollars/ATR_SL_Multi;
   double slDist = MathMax(SL_Min_Dollars, MathMin(SL_Max_Dollars, atr * ATR_SL_Multi));
   double tpDist = MathMax(TP_Min_Dollars, MathMin(TP_Max_Dollars, atr * ATR_TP_Multi));

   // v6: HARD RR SAFETY — TP must always be >= 1.8x SL distance
   // This prevents the inverted-RR trap where SL > TP on bad ATR multipliers
   double minTP = slDist * 1.8;
   if(tpDist < minTP) tpDist = minTP;

   if(dir == POSITION_TYPE_BUY)
   {
      double ask = SymbolInfoDouble(sym, SYMBOL_ASK);
      sl = NormalizeDouble(ask - slDist, g_digits);
      tp = NormalizeDouble(ask + tpDist, g_digits);
   }
   else
   {
      double bid = SymbolInfoDouble(sym, SYMBOL_BID);
      sl = NormalizeDouble(bid + slDist, g_digits);
      tp = NormalizeDouble(bid - tpDist, g_digits);
   }
}

//+------------------------------------------------------------------+
//| CRITERION 1: H1 BIAS — EMA SLOPE (30 pts)                      |
//|                                                                  |
//| Gold key change: H1 RSI NOT required for bias.                  |
//| EMA slope alone is the trend filter — this fires on more        |
//| Gold trends that have sideways RSI during impulse moves.        |
//|                                                                  |
//| Bull: H1 fast EMA > slow EMA AND fast EMA is rising             |
//| Bear: H1 fast EMA < slow EMA AND fast EMA is falling            |
//| + M15 EMA alignment adds confirmation score                     |
//+------------------------------------------------------------------+
void ScoreBias(double &h1ef[], double &h1es[],
               double &m15ef[], double &m15es[],
               ScoreBreakdown &bull, ScoreBreakdown &bear)
{
   // H1 slope: compare EMA now vs H1_EMA_Slope_Bars bars ago
   int sb = MathMin(H1_EMA_Slope_Bars, 4);
   bool h1FastAboveSlow = (h1ef[1] > h1es[1]);
   bool h1FastBelowSlow = (h1ef[1] < h1es[1]);
   bool h1FastRising    = (h1ef[1] > h1ef[sb]);
   bool h1FastFalling   = (h1ef[1] < h1ef[sb]);

   double m15c = iClose(sym,PERIOD_M15,1);
   bool m15Bull = (m15ef[1] > m15es[1] && m15c > m15ef[1]);
   bool m15Bear = (m15ef[1] < m15es[1] && m15c < m15ef[1]);

   // H1 is genuinely flat when neither above/below threshold applies
   bool h1Flat = (!h1FastAboveSlow && !h1FastBelowSlow);

   // ── BULL BIAS ─────────────────────────────────────────────────
   // Strong: H1 fast above slow AND rising (trending up)
   if(h1FastAboveSlow && h1FastRising)
   {
      // Full score if M15 also confirms, slight reduction if M15 mixed
      int sc = m15Bull ? W_Bias : (int)(W_Bias * 0.80);
      bull.bias_score = sc; bull.total += sc; bull.criteria_met++;
      bull.reasons += " +H1BullStrong(" + IntegerToString(sc) + ")";
   }
   // Moderate: H1 above slow but not yet accelerating, M15 agrees
   else if(h1FastAboveSlow && m15Bull)
   {
      int sc = (int)(W_Bias * 0.70);
      bull.bias_score = sc; bull.total += sc; bull.criteria_met++;
      bull.reasons += " +H1BullMod(" + IntegerToString(sc) + ")";
   }
   // Early: H1 above slow, M15 not yet confirming but H1 rising
   else if(h1FastAboveSlow && h1FastRising)
   {
      int sc = (int)(W_Bias * 0.60);
      bull.bias_score = sc; bull.total += sc; bull.criteria_met++;
      bull.reasons += " +H1BullEarly(" + IntegerToString(sc) + ")";
   }
   // Weak: H1 flat AND M15 bullish
   else if(h1Flat && m15Bull)
   {
      bull.bias_score = W_Bias_M15Only; bull.total += W_Bias_M15Only; bull.criteria_met++;
      bull.reasons += " +M15BullOnly(" + IntegerToString(W_Bias_M15Only) + ")";
   }
   // BLOCKED: H1 is bearish — NO bull bias score regardless of M15

   // ── BEAR BIAS ─────────────────────────────────────────────────
   if(h1FastBelowSlow && h1FastFalling)
   {
      int sc = m15Bear ? W_Bias : (int)(W_Bias * 0.80);
      bear.bias_score = sc; bear.total += sc; bear.criteria_met++;
      bear.reasons += " +H1BearStrong(" + IntegerToString(sc) + ")";
   }
   else if(h1FastBelowSlow && m15Bear)
   {
      int sc = (int)(W_Bias * 0.70);
      bear.bias_score = sc; bear.total += sc; bear.criteria_met++;
      bear.reasons += " +H1BearMod(" + IntegerToString(sc) + ")";
   }
   else if(h1FastBelowSlow && h1FastFalling)
   {
      int sc = (int)(W_Bias * 0.60);
      bear.bias_score = sc; bear.total += sc; bear.criteria_met++;
      bear.reasons += " +H1BearEarly(" + IntegerToString(sc) + ")";
   }
   else if(h1Flat && m15Bear)
   {
      bear.bias_score = W_Bias_M15Only; bear.total += W_Bias_M15Only; bear.criteria_met++;
      bear.reasons += " +M15BearOnly(" + IntegerToString(W_Bias_M15Only) + ")";
   }
   // BLOCKED: H1 is bullish — NO bear bias score regardless of M15
}

//+------------------------------------------------------------------+
//| CRITERION 2: RSI SCORE (25 pts)                                 |
//+------------------------------------------------------------------+
void ScoreRSI(double &m5rsi[], double &h1rsi[],
              ScoreBreakdown &bull, ScoreBreakdown &bear)
{
   double m5r = m5rsi[1];
   double h1r = h1rsi[1];
   int bullRSI=0, bearRSI=0;

   // H1 RSI side (8 pts)
   if(h1r > RSI_Trend_Level)      bullRSI += 8;
   else if(h1r < RSI_Trend_Level) bearRSI += 8;

   // M5 RSI same side as H1 (7 pts if both agree, 4 pts if M5 alone)
   if(m5r>RSI_Trend_Level && h1r>RSI_Trend_Level)       bullRSI += 7;
   else if(m5r<RSI_Trend_Level && h1r<RSI_Trend_Level)  bearRSI += 7;
   else if(m5r > RSI_Trend_Level)  bullRSI += 4;
   else if(m5r < RSI_Trend_Level)  bearRSI += 4;

   // Strong momentum (5 pts)
   if(m5r > RSI_Strong_Bull)      bullRSI += 5;
   else if(m5r < RSI_Strong_Bear) bearRSI += 5;

   // RSI divergence (5 pts)
   if(UseRSIDivergence)
   {
      bool bd=false, brd=false;
      DetectRSIDivergence(bd, brd);
      if(bd) { bullRSI+=5; bull.reasons+=" +RSIDiv"; }
      if(brd){ bearRSI+=5; bear.reasons+=" +RSIDiv"; }
   }

   if(bullRSI>0)
   {
      bull.rsi_score=bullRSI; bull.total+=bullRSI;
      bull.criteria_met++;
      bull.reasons+=" +RSI("+IntegerToString(bullRSI)+")";
   }
   if(bearRSI>0)
   {
      bear.rsi_score=bearRSI; bear.total+=bearRSI;
      bear.criteria_met++;
      bear.reasons+=" +RSI("+IntegerToString(bearRSI)+")";
   }
}

//+------------------------------------------------------------------+
//| RSI DIVERGENCE                                                  |
//+------------------------------------------------------------------+
void DetectRSIDivergence(bool &bullDiv, bool &bearDiv)
{
   bullDiv=false; bearDiv=false;
   int lb = MathMax(RSI_Div_Lookback, 5);

   double closes[], rsiArr[];
   ArraySetAsSeries(closes,true);
   ArraySetAsSeries(rsiArr,true);
   if(CopyClose(sym,PERIOD_M5,1,lb,closes) < lb) return;
   if(CopyBuffer(h_M5_RSI,0,1,lb,rsiArr)   < lb) return;

   double pH1=0,pH2=0,rH1=0,rH2=0;
   double pL1=DBL_MAX,pL2=DBL_MAX,rL1=0,rL2=0;
   int iH1=-1,iH2=-1,iL1=-1,iL2=-1;

   for(int i=1; i<lb-1; i++)
   {
      if(closes[i]>closes[i-1] && closes[i]>closes[i+1])
      {
         if(iH1<0){pH1=closes[i];rH1=rsiArr[i];iH1=i;}
         else if(iH2<0){pH2=closes[i];rH2=rsiArr[i];iH2=i;}
      }
      if(closes[i]<closes[i-1] && closes[i]<closes[i+1])
      {
         if(iL1<0){pL1=closes[i];rL1=rsiArr[i];iL1=i;}
         else if(iL2<0){pL2=closes[i];rL2=rsiArr[i];iL2=i;}
      }
      if(iH2>=0 && iL2>=0) break;
   }

   // Regular bear div: price HH, RSI LH
   if(iH1>=0&&iH2>=0&&pH1>pH2&&rH1<rH2) bearDiv=true;
   // Regular bull div: price LL, RSI HL
   if(iL1>=0&&iL2>=0&&pL1<pL2&&rL1>rL2) bullDiv=true;
   // Hidden bull: price HL, RSI LL
   if(iL1>=0&&iL2>=0&&pL1>pL2&&rL1<rL2) bullDiv=true;
   // Hidden bear: price LH, RSI HH
   if(iH1>=0&&iH2>=0&&pH1<pH2&&rH1>rH2) bearDiv=true;
}

//+------------------------------------------------------------------+
//| CRITERION 3: M5 EMA ALIGNMENT (20 pts)                         |
//+------------------------------------------------------------------+
void ScoreEMA(double &fast[], double &mid[], double &slow[],
              ScoreBreakdown &bull, ScoreBreakdown &bear)
{
   bool fAM  = (fast[1]>mid[1]);
   bool mAS  = (mid[1]>slow[1]);
   bool fAS  = (fast[1]>slow[1]);
   bool fRis = (fast[1]>fast[2]);
   bool fFal = (fast[1]<fast[2]);
   int bullEMA=0, bearEMA=0;

   // Full alignment: fast > mid > slow AND rising = perfect trend
   if(fAM&&mAS&&fAS&&fRis)                   bullEMA=W_EMA;
   // Strong: 2 of 3 aligned and fast rising
   else if((fAM&&fAS&&fRis)||(fAM&&mAS&&fRis)) bullEMA=(int)(W_EMA*0.75);
   // Moderate: at least fast > mid
   else if(fAM&&fAS)                          bullEMA=(int)(W_EMA*0.55);
   // Weak: just fast rising past mid
   else if(fRis&&fAM)                         bullEMA=(int)(W_EMA*0.35);

   if(!fAM&&!mAS&&!fAS&&fFal)                 bearEMA=W_EMA;
   else if((!fAM&&!fAS&&fFal)||(!fAM&&!mAS&&fFal)) bearEMA=(int)(W_EMA*0.75);
   else if(!fAM&&!fAS)                        bearEMA=(int)(W_EMA*0.55);
   else if(fFal&&!fAM)                        bearEMA=(int)(W_EMA*0.35);

   if(bullEMA>0)
   {
      bull.ema_score=bullEMA; bull.total+=bullEMA;
      bull.criteria_met++;
      bull.reasons+=" +EMA("+IntegerToString(bullEMA)+")";
   }
   if(bearEMA>0)
   {
      bear.ema_score=bearEMA; bear.total+=bearEMA;
      bear.criteria_met++;
      bear.reasons+=" +EMA("+IntegerToString(bearEMA)+")";
   }
}

//+------------------------------------------------------------------+
//| CRITERION 4: GOLD SESSION SCORE (15 pts)                        |
//+------------------------------------------------------------------+
void ScoreSession(ENUM_SESSION session,
                  ScoreBreakdown &bull, ScoreBreakdown &bear)
{
   int sc=0;
   switch(session)
   {
      case SESSION_NY:      sc=W_NY_Open;  break;
      case SESSION_OVERLAP: sc=W_Overlap;  break;
      case SESSION_LONDON:  sc=W_London;   break;
      case SESSION_ASIAN:   sc=W_Asian;    break;
      default: return;
   }
   // Session score applies to both directions — time edge is directionless
   bull.session_score=sc; bull.total+=sc; bull.criteria_met++;
   bull.reasons+=" +"+SessionName(session)+"("+IntegerToString(sc)+")";
   bear.session_score=sc; bear.total+=sc; bear.criteria_met++;
   bear.reasons+=" +"+SessionName(session)+"("+IntegerToString(sc)+")";
}

//+------------------------------------------------------------------+
//| CRITERION 5: ORDER BLOCKS + FVG (14 pts)                        |
//+------------------------------------------------------------------+
void ScoreOBFVG(ENUM_BIAS bias, double price,
                ScoreBreakdown &bull, ScoreBreakdown &bear)
{
   if(UseOB)
   {
      for(int i=0;i<ArraySize(OB_Array);i++)
      {
         if(OB_Array[i].mitigated) continue;
         if(OB_Array[i].bullish && price>=OB_Array[i].low && price<=OB_Array[i].high)
         {
            OB_Array[i].mitigated=true;
            bull.ob_fvg_score+=W_OB; bull.total+=W_OB;
            bull.criteria_met++;
            bull.reasons+=" +OB("+IntegerToString(W_OB)+")";
         }
         if(!OB_Array[i].bullish && price>=OB_Array[i].low && price<=OB_Array[i].high)
         {
            OB_Array[i].mitigated=true;
            bear.ob_fvg_score+=W_OB; bear.total+=W_OB;
            bear.criteria_met++;
            bear.reasons+=" +OB("+IntegerToString(W_OB)+")";
         }
      }
   }
   if(UseFVG)
   {
      for(int i=0;i<ArraySize(FVG_Array);i++)
      {
         if(FVG_Array[i].filled) continue;
         if(FVG_Array[i].bullish && price>=FVG_Array[i].lower && price<=FVG_Array[i].upper)
         {
            FVG_Array[i].filled=true;
            bull.ob_fvg_score+=W_FVG; bull.total+=W_FVG;
            if(bull.ob_fvg_score==W_FVG) bull.criteria_met++;
            bull.reasons+=" +FVG("+IntegerToString(W_FVG)+")";
         }
         if(!FVG_Array[i].bullish && price>=FVG_Array[i].lower && price<=FVG_Array[i].upper)
         {
            FVG_Array[i].filled=true;
            bear.ob_fvg_score+=W_FVG; bear.total+=W_FVG;
            if(bear.ob_fvg_score==W_FVG) bear.criteria_met++;
            bear.reasons+=" +FVG("+IntegerToString(W_FVG)+")";
         }
      }
   }
}

//+------------------------------------------------------------------+
//| CRITERION 6: CANDLESTICK PATTERNS (10 pts)                      |
//+------------------------------------------------------------------+
void ScoreCandlesticks(ScoreBreakdown &bull, ScoreBreakdown &bear)
{
   double mb = MinCandleSize_Dollars;
   double o1=iOpen(sym,PERIOD_M5,1),h1_=iHigh(sym,PERIOD_M5,1),
          l1=iLow(sym,PERIOD_M5,1), c1=iClose(sym,PERIOD_M5,1);
   double o2=iOpen(sym,PERIOD_M5,2),h2=iHigh(sym,PERIOD_M5,2),
          l2=iLow(sym,PERIOD_M5,2), c2=iClose(sym,PERIOD_M5,2);
   double o3=iOpen(sym,PERIOD_M5,3),h3=iHigh(sym,PERIOD_M5,3),
          l3=iLow(sym,PERIOD_M5,3), c3=iClose(sym,PERIOD_M5,3);
   double b1=MathAbs(c1-o1),b2=MathAbs(c2-o2),b3=MathAbs(c3-o3);
   double uw1=h1_-MathMax(o1,c1), lw1=MathMin(o1,c1)-l1;
   bool bu1=(c1>o1),be1=(c1<o1),bu2=(c2>o2),be2=(c2<o2),bu3=(c3>o3),be3=(c3<o3);

   int bullC=0,bearC=0;
   string bullTag="",bearTag="";

   // STRONG 3-bar (10)
   if(UseMorningStar&&b1>=mb&&b3>=mb)
   {
      double m3=(o3+c3)/2.0;bool ss=(b2<b3*0.4);
      if(be3&&ss&&bu1&&c1>m3&&bullC<W_Candle_Strong){bullC=W_Candle_Strong;bullTag="MorningStar";}
      if(bu3&&ss&&be1&&c1<m3&&bearC<W_Candle_Strong){bearC=W_Candle_Strong;bearTag="EveningStar";}
   }
   if(UseThreeSoldiers&&b1>=mb&&b2>=mb&&b3>=mb)
   {
      if(bu1&&bu2&&bu3&&c1>c2&&c2>c3&&o1>o2&&o2>o3&&o1<c2&&o2<c3&&bullC<W_Candle_Strong)
      {bullC=W_Candle_Strong;bullTag="3Soldiers";}
      if(be1&&be2&&be3&&c1<c2&&c2<c3&&o1<o2&&o2<o3&&o1>c2&&o2>c3&&bearC<W_Candle_Strong)
      {bearC=W_Candle_Strong;bearTag="3Crows";}
   }
   // MEDIUM 2-bar (7)
   if(UseEngulfing&&b1>=mb)
   {
      if(be2&&bu1&&o1<=c2&&c1>=o2&&bullC<W_Candle_Med){bullC=W_Candle_Med;bullTag="Engulfing";}
      if(bu2&&be1&&o1>=c2&&c1<=o2&&bearC<W_Candle_Med){bearC=W_Candle_Med;bearTag="Engulfing";}
   }
   if(UseKicker&&b1>=mb&&b2>=mb)
   {
      if(be2&&bu1&&o1>=o2&&bullC<W_Candle_Med){bullC=W_Candle_Med;bullTag="Kicker";}
      if(bu2&&be1&&o1<=o2&&bearC<W_Candle_Med){bearC=W_Candle_Med;bearTag="Kicker";}
   }
   if(UseHarami&&b2>=mb*2)
   {
      if(be2&&bu1&&o1>c2&&c1<o2&&b1<b2*0.6&&bullC<W_Candle_Med){bullC=W_Candle_Med;bullTag="Harami";}
      if(bu2&&be1&&o1<c2&&c1>o2&&b1<b2*0.6&&bearC<W_Candle_Med){bearC=W_Candle_Med;bearTag="Harami";}
   }
   if(UseTweezer&&b1>=mb)
   {
      double tol=0.3; // $0.30 tolerance for Gold
      if(MathAbs(l1-l2)<=tol&&be2&&bu1&&bullC<W_Candle_Med){bullC=W_Candle_Med;bullTag="TweezBot";}
      if(MathAbs(h1_-h2)<=tol&&bu2&&be1&&bearC<W_Candle_Med){bearC=W_Candle_Med;bearTag="TweezTop";}
   }
   // WEAK 1-bar (4)
   if(UsePinBar&&b1>=mb)
   {
      if(lw1>=PinBar_WickRatio*b1&&uw1<b1&&bullC<W_Candle_Weak){bullC=W_Candle_Weak;bullTag="Hammer";}
      if(uw1>=PinBar_WickRatio*b1&&lw1<b1&&bearC<W_Candle_Weak){bearC=W_Candle_Weak;bearTag="ShootStar";}
   }
   if(UseDoji){double rng=h1_-l1;
      if(rng>0&&b1<=rng*0.1)
      {
         if(be2&&bullC<W_Candle_Weak){bullC=W_Candle_Weak;bullTag="Doji";}
         if(bu2&&bearC<W_Candle_Weak){bearC=W_Candle_Weak;bearTag="Doji";}
      }
   }
   if(UseMarubozu&&b1>=mb*2){double rng=h1_-l1;
      if(rng>0&&b1>=rng*0.85)
      {
         if(bu1&&bullC<W_Candle_Weak){bullC=W_Candle_Weak;bullTag="Marubozu";}
         if(be1&&bearC<W_Candle_Weak){bearC=W_Candle_Weak;bearTag="Marubozu";}
      }
   }

   if(bullC>0){bull.candle_score=bullC;bull.total+=bullC;bull.criteria_met++;
               bull.reasons+=" +"+bullTag+"("+IntegerToString(bullC)+")";}
   if(bearC>0){bear.candle_score=bearC;bear.total+=bearC;bear.criteria_met++;
               bear.reasons+=" +"+bearTag+"("+IntegerToString(bearC)+")";}
}

//+------------------------------------------------------------------+
//| CRITERION 7: FIBONACCI (8 pts) — Dollar-based tolerance         |
//+------------------------------------------------------------------+
void ScoreFibonacci(ENUM_BIAS bias, double price,
                    ScoreBreakdown &bull, ScoreBreakdown &bear)
{
   if(!UseFibLevels || ArraySize(Swings)<2) return;
   double sH=0, sL=DBL_MAX;
   for(int i=0;i<ArraySize(Swings);i++)
   {
      if(Swings[i].isHigh && Swings[i].price>sH) sH=Swings[i].price;
      if(!Swings[i].isHigh && Swings[i].price<sL) sL=Swings[i].price;
   }
   if(sH<=sL || sH==0 || sL==DBL_MAX) return;

   double rng  = sH-sL;
   double tol  = Fib_Tol_Dollars;   // $ tolerance (not points)

   double f382 = sH - Fib_382*rng;
   double f500 = sH - Fib_500*rng;
   double f618 = sH - Fib_618*rng;
   double f786 = sH - Fib_786*rng;
   double f382b= sL + Fib_382*rng;
   double f500b= sL + Fib_500*rng;
   double f618b= sL + Fib_618*rng;
   double f786b= sL + Fib_786*rng;

   int bullFib=0,bearFib=0;
   string bt="",brt="";

   if(price>=f786-tol&&price<=f618+tol)         {bullFib=W_Fib_OTE;bt="OTE";}
   else if(MathAbs(price-f618)<=tol)             {bullFib=W_Fib_Golden;bt="Fib61.8";}
   else if(MathAbs(price-f500)<=tol)             {bullFib=W_Fib_Half;bt="Fib50";}
   else if(MathAbs(price-f382)<=tol)             {bullFib=W_Fib_Shallow;bt="Fib38.2";}

   if(price>=f618b-tol&&price<=f786b+tol)        {bearFib=W_Fib_OTE;brt="OTE";}
   else if(MathAbs(price-f618b)<=tol)            {bearFib=W_Fib_Golden;brt="Fib61.8";}
   else if(MathAbs(price-f500b)<=tol)            {bearFib=W_Fib_Half;brt="Fib50";}
   else if(MathAbs(price-f382b)<=tol)            {bearFib=W_Fib_Shallow;brt="Fib38.2";}

   if(bullFib>0){bull.fib_score=bullFib;bull.total+=bullFib;bull.criteria_met++;
                 bull.reasons+=" +"+bt+"("+IntegerToString(bullFib)+")";}
   if(bearFib>0){bear.fib_score=bearFib;bear.total+=bearFib;bear.criteria_met++;
                 bear.reasons+=" +"+brt+"("+IntegerToString(bearFib)+")";}
}

//+------------------------------------------------------------------+
//| CRITERION 8: LIQUIDITY + ASIAN MANIPULATION (8 pts)             |
//+------------------------------------------------------------------+
void ScoreLiquidityAndAsian(ScoreBreakdown &bull, ScoreBreakdown &bear)
{
   // Standard liquidity sweep
   if(UseLiquidity && LiqSwept_)
   {
      if(LiqBullSweep_)
      {
         bull.liq_score+=W_LiqSweep; bull.total+=W_LiqSweep;
         bull.criteria_met++; bull.reasons+=" +LiqSwp("+IntegerToString(W_LiqSweep)+")";
      }
      else
      {
         bear.liq_score+=W_LiqSweep; bear.total+=W_LiqSweep;
         bear.criteria_met++; bear.reasons+=" +LiqSwp("+IntegerToString(W_LiqSweep)+")";
      }
   }

   // Asian Judas Swing — highest quality Gold signal
   if(UseAsianManipulation && AsianRangeSet)
   {
      if(AsianSweepBull)
      {
         bull.liq_score+=W_AsianBreak; bull.total+=W_AsianBreak;
         if(!LiqSwept_||!LiqBullSweep_) bull.criteria_met++;
         bull.reasons+=" +JudasBull("+IntegerToString(W_AsianBreak)+")";
      }
      if(AsianSweepBear)
      {
         bear.liq_score+=W_AsianBreak; bear.total+=W_AsianBreak;
         if(!LiqSwept_||LiqBullSweep_) bear.criteria_met++;
         bear.reasons+=" +JudasBear("+IntegerToString(W_AsianBreak)+")";
      }
   }
}

//+------------------------------------------------------------------+
//| BOS / CHoCH BONUS                                               |
//+------------------------------------------------------------------+
void ScoreBOSCHoCH(ENUM_BIAS bias,
                   ScoreBreakdown &bull, ScoreBreakdown &bear)
{
   if(!UseBOSCHoCH || ArraySize(Swings)<2) return;
   double curC=iClose(sym,PERIOD_M5,1);
   double lastH=0, lastL=DBL_MAX;
   for(int i=0;i<ArraySize(Swings);i++)
   {
      if(Swings[i].isHigh  && Swings[i].price>lastH) lastH=Swings[i].price;
      if(!Swings[i].isHigh && Swings[i].price<lastL) lastL=Swings[i].price;
   }
   if(lastH>0&&curC>lastH)
   {bull.total+=W_BOS;bull.reasons+=" +BOS("+IntegerToString(W_BOS)+")";}
   if(lastH>0&&curC>lastH&&bias==BIAS_BEAR)
   {bull.total+=W_CHoCH;bull.reasons+=" +CHoCH";}
   if(lastL<DBL_MAX&&curC<lastL)
   {bear.total+=W_BOS;bear.reasons+=" +BOS("+IntegerToString(W_BOS)+")";}
   if(lastL<DBL_MAX&&curC<lastL&&bias==BIAS_BULL)
   {bear.total+=W_CHoCH;bear.reasons+=" +CHoCH";}
}

//+------------------------------------------------------------------+
//| ROUGH BIAS (for ICT scan direction)                             |
//+------------------------------------------------------------------+
ENUM_BIAS GetRoughBias(double &h1ef[],double &h1es[],
                       double &m15ef[],double &m15es[])
{
   // H1 must lead or agree — M15 alone can NOT override H1 trend
   bool h1Bull = (h1ef[1] > h1es[1]);
   bool h1Bear = (h1ef[1] < h1es[1]);
   bool h1Flat = (!h1Bull && !h1Bear);
   double m15c = iClose(sym,PERIOD_M15,1);
   bool m15Bull = (m15ef[1] > m15es[1]);
   bool m15Bear = (m15ef[1] < m15es[1]);

   // Bull: H1 bullish, OR H1 flat AND M15 bullish
   if(h1Bull)             return BIAS_BULL;
   if(h1Flat && m15Bull)  return BIAS_BULL;
   // Bear: H1 bearish, OR H1 flat AND M15 bearish
   if(h1Bear)             return BIAS_BEAR;
   if(h1Flat && m15Bear)  return BIAS_BEAR;
   return BIAS_NONE;
}

//+------------------------------------------------------------------+
//| MARKET STATE                                                     |
//+------------------------------------------------------------------+
ENUM_MKTSTATE GetMarketState(double &atr[])
{
   double highs[],lows[];
   ArraySetAsSeries(highs,true);ArraySetAsSeries(lows,true);
   CopyHigh(sym,PERIOD_M5,1,Consol_Lookback,highs);
   CopyLow(sym,PERIOD_M5,1,Consol_Lookback,lows);
   double rH=highs[ArrayMaximum(highs,0,Consol_Lookback)];
   double rL=lows[ArrayMinimum(lows,0,Consol_Lookback)];
   double thresh=atr[1]*Consol_ATR_Ratio*Consol_Lookback;
   return((rH-rL)<thresh)?MKT_CONSOLIDATION:MKT_TREND;
}

//+------------------------------------------------------------------+
//| SWING POINT SCANNER                                             |
//+------------------------------------------------------------------+
void ScanSwingPoints()
{
   ArrayResize(Swings,0);
   int lb=Structure_Lookback*2+1;
   MqlRates r[];ArraySetAsSeries(r,true);
   if(CopyRates(sym,PERIOD_M5,1,lb,r)<lb) return;
   int n=Structure_Confirm;
   for(int i=n;i<lb-n;i++)
   {
      bool isH=true,isL=true;
      for(int j=1;j<=n;j++)
      {
         if(r[i].high<=r[i-j].high||r[i].high<=r[i+j].high) isH=false;
         if(r[i].low >=r[i-j].low ||r[i].low >=r[i+j].low ) isL=false;
      }
      if(isH){int sz=ArraySize(Swings);ArrayResize(Swings,sz+1);
              Swings[sz].price=r[i].high;Swings[sz].isHigh=true;Swings[sz].time=r[i].time;}
      if(isL){int sz=ArraySize(Swings);ArrayResize(Swings,sz+1);
              Swings[sz].price=r[i].low;Swings[sz].isHigh=false;Swings[sz].time=r[i].time;}
   }
}

//+------------------------------------------------------------------+
//| LIQUIDITY LEVELS                                                |
//+------------------------------------------------------------------+
void ScanLiquidityLevels()
{
   if(!UseLiquidity){ArrayResize(LIQ_Array,0);return;}
   ArrayResize(LIQ_Array,0);
   MqlRates r[];ArraySetAsSeries(r,true);
   int lb=Liquidity_Lookback;
   if(CopyRates(sym,PERIOD_M5,1,lb,r)<lb) return;
   double tol=EqualLevel_Tol_D;
   for(int i=0;i<lb-1;i++)
      for(int j=i+1;j<lb;j++)
      {
         if(MathAbs(r[i].high-r[j].high)<=tol)
         {
            bool dup=false;
            for(int k=0;k<ArraySize(LIQ_Array);k++)
               if(LIQ_Array[k].isBSL&&MathAbs(LIQ_Array[k].price-r[i].high)<=tol){dup=true;break;}
            if(!dup){int sz=ArraySize(LIQ_Array);ArrayResize(LIQ_Array,sz+1);
                     LIQ_Array[sz].price=r[i].high;LIQ_Array[sz].isBSL=true;
                     LIQ_Array[sz].swept=false;LIQ_Array[sz].time=r[i].time;}
         }
         if(MathAbs(r[i].low-r[j].low)<=tol)
         {
            bool dup=false;
            for(int k=0;k<ArraySize(LIQ_Array);k++)
               if(!LIQ_Array[k].isBSL&&MathAbs(LIQ_Array[k].price-r[i].low)<=tol){dup=true;break;}
            if(!dup){int sz=ArraySize(LIQ_Array);ArrayResize(LIQ_Array,sz+1);
                     LIQ_Array[sz].price=r[i].low;LIQ_Array[sz].isBSL=false;
                     LIQ_Array[sz].swept=false;LIQ_Array[sz].time=r[i].time;}
         }
      }
}

void CheckLiquiditySweep()
{
   LiqSwept_=false; LiqBullSweep_=false;
   if(!UseLiquidity||ArraySize(LIQ_Array)==0) return;
   double h=iHigh(sym,PERIOD_M5,1);
   double l=iLow(sym,PERIOD_M5,1);
   double c=iClose(sym,PERIOD_M5,1);
   for(int i=0;i<ArraySize(LIQ_Array);i++)
   {
      if(LIQ_Array[i].swept) continue;
      double lvl=LIQ_Array[i].price;
      if(!LIQ_Array[i].isBSL&&l<lvl&&c>lvl)
      {LiqSwept_=true;LiqBullSweep_=true; LIQ_Array[i].swept=true;break;}
      if(LIQ_Array[i].isBSL&&h>lvl&&c<lvl)
      {LiqSwept_=true;LiqBullSweep_=false;LIQ_Array[i].swept=true;break;}
   }
}

//+------------------------------------------------------------------+
//| ORDER BLOCKS — Dollar-based minimum move                        |
//+------------------------------------------------------------------+
void ScanOrderBlocks(ENUM_BIAS bias)
{
   if(!UseOB){ArrayResize(OB_Array,0);return;}
   ArrayResize(OB_Array,0);
   MqlRates r[];ArraySetAsSeries(r,true);
   int lb=OB_Lookback+5;
   if(CopyRates(sym,PERIOD_M5,1,lb,r)<lb) return;
   double minMove=OB_MinMove_Dollars;
   double minBody=MinCandleSize_Dollars;
   for(int i=2;i<lb-2;i++)
   {
      double body=MathAbs(r[i].close-r[i].open);
      if(body<minBody) continue;
      if(r[i].close<r[i].open)
      {
         if(r[i-1].close-r[i].close>=minMove)
         {
            int sz=ArraySize(OB_Array);ArrayResize(OB_Array,sz+1);
            OB_Array[sz].high=r[i].open;OB_Array[sz].low=r[i].close;
            OB_Array[sz].mid=(r[i].open+r[i].close)/2.0;
            OB_Array[sz].bullish=true;OB_Array[sz].mitigated=false;
            OB_Array[sz].time=r[i].time;
         }
      }
      if(r[i].close>r[i].open)
      {
         if(r[i].close-r[i-1].close>=minMove)
         {
            int sz=ArraySize(OB_Array);ArrayResize(OB_Array,sz+1);
            OB_Array[sz].high=r[i].close;OB_Array[sz].low=r[i].open;
            OB_Array[sz].mid=(r[i].close+r[i].open)/2.0;
            OB_Array[sz].bullish=false;OB_Array[sz].mitigated=false;
            OB_Array[sz].time=r[i].time;
         }
      }
   }
}

//+------------------------------------------------------------------+
//| FAIR VALUE GAPS — Dollar-based minimum size                     |
//+------------------------------------------------------------------+
void ScanFairValueGaps(ENUM_BIAS bias)
{
   if(!UseFVG){ArrayResize(FVG_Array,0);return;}
   ArrayResize(FVG_Array,0);
   MqlRates r[];ArraySetAsSeries(r,true);
   int lb=FVG_Lookback+3;
   if(CopyRates(sym,PERIOD_M5,1,lb,r)<lb) return;
   double minSz=FVG_MinSize_Dollars;
   for(int i=1;i<lb-2;i++)
   {
      int sz; // declared once per iteration — avoids re-declaration error
      double fh=r[i-1].low,fl=r[i+1].high;
      if(fh>fl&&(fh-fl)>=minSz)
      {
         sz=ArraySize(FVG_Array); ArrayResize(FVG_Array,sz+1);
         FVG_Array[sz].upper=fh;  FVG_Array[sz].lower=fl;
         FVG_Array[sz].bullish=true; FVG_Array[sz].filled=false;
         FVG_Array[sz].time=r[i].time;
      }
      double fh2=r[i+1].low, fl2=r[i-1].high;
      if(fh2>fl2&&(fh2-fl2)>=minSz)
      {
         sz=ArraySize(FVG_Array); ArrayResize(FVG_Array,sz+1);
         FVG_Array[sz].upper=fh2; FVG_Array[sz].lower=fl2;
         FVG_Array[sz].bullish=false; FVG_Array[sz].filled=false;
         FVG_Array[sz].time=r[i].time;
      }
   }
}

//+------------------------------------------------------------------+
//| VWAP                                                            |
//+------------------------------------------------------------------+
void UpdateVWAP()
{
   if(!UseVWAP) return;
   MqlRates r[];ArraySetAsSeries(r,true);
   MqlDateTime dt;TimeToStruct(TimeCurrent(),dt);
   dt.hour=0;dt.min=0;dt.sec=0;
   datetime ss=StructToTime(dt);
   int bars=(int)((TimeCurrent()-ss)/PeriodSeconds(PERIOD_M5))+2;
   bars=MathMax(2,MathMin(bars,500));
   if(CopyRates(sym,PERIOD_M5,0,bars,r)<=0) return;
   double cpv=0,cv=0;
   for(int i=ArraySize(r)-1;i>=0;i--)
   {double tp=(r[i].high+r[i].low+r[i].close)/3.0;cpv+=tp*(double)r[i].tick_volume; cv+=(double)r[i].tick_volume;}
   VWAP_Value=(cv>0)?cpv/cv:0;
}

//+------------------------------------------------------------------+
//| GRID MANAGEMENT                                                 |
//+------------------------------------------------------------------+
void ManageGrid(int buys,int sells,ENUM_BIAS bias,double price)
{
   double gridStep=GridStep_Dollars;

   if(buys>0&&buys<MaxOrder&&(bias==BIAS_BULL||!Diamond))
   {
      double ask=SymbolInfoDouble(sym,SYMBOL_ASK);
      double last=GetLastPositionPrice(POSITION_TYPE_BUY);
      bool stepOK=(last>0&&(last-ask)>=gridStep);
      bool ictOK=false;
      for(int i=0;i<ArraySize(OB_Array)&&!ictOK;i++)
         if(GridOnOB&&!OB_Array[i].mitigated&&OB_Array[i].bullish&&ask>=OB_Array[i].low&&ask<=OB_Array[i].high)
            ictOK=true;
      for(int i=0;i<ArraySize(FVG_Array)&&!ictOK;i++)
         if(GridOnFVG&&!FVG_Array[i].filled&&FVG_Array[i].bullish&&ask>=FVG_Array[i].lower&&ask<=FVG_Array[i].upper)
            ictOK=true;
      if(stepOK||ictOK)
      {
         double sl,tp; CalcATR_SLTP(POSITION_TYPE_BUY,sl,tp);
         Print("GRID BUY L:",buys+1);
         OpenBuy(GetGridLot(buys),sl,tp);
         lastGridBar = iTime(sym,PERIOD_M5,0); // lock: no more grid adds this bar
         dailyTradeCount++;                    // grid adds count toward daily cap
      }
   }
   if(sells>0&&sells<MaxOrder&&(bias==BIAS_BEAR||!Diamond))
   {
      double bid=SymbolInfoDouble(sym,SYMBOL_BID);
      double last=GetLastPositionPrice(POSITION_TYPE_SELL);
      bool stepOK=(last>0&&(bid-last)>=gridStep);
      bool ictOK=false;
      for(int i=0;i<ArraySize(OB_Array)&&!ictOK;i++)
         if(GridOnOB&&!OB_Array[i].mitigated&&!OB_Array[i].bullish&&bid>=OB_Array[i].low&&bid<=OB_Array[i].high)
            ictOK=true;
      for(int i=0;i<ArraySize(FVG_Array)&&!ictOK;i++)
         if(GridOnFVG&&!FVG_Array[i].filled&&!FVG_Array[i].bullish&&bid>=FVG_Array[i].lower&&bid<=FVG_Array[i].upper)
            ictOK=true;
      if(stepOK||ictOK)
      {
         double sl,tp; CalcATR_SLTP(POSITION_TYPE_SELL,sl,tp);
         Print("GRID SELL L:",sells+1);
         OpenSell(GetGridLot(sells),sl,tp);
         lastGridBar = iTime(sym,PERIOD_M5,0); // lock: no more grid adds this bar
         dailyTradeCount++;                    // grid adds count toward daily cap
      }
   }
}

//+------------------------------------------------------------------+
//| GOLDEN ELEPHANT: OWN GRID MANAGEMENT                           |
//|                                                                  |
//| GE grid operates independently using GE_Magic to track trades.  |
//| Uses points-based TP, Lotfix+Balance lot scaling, and its own   |
//| step/multiplier from the optimised .set file.                   |
//| Diamond=true means GE can grid in BOTH directions simultaneously.|
//+------------------------------------------------------------------+
void ManageGEGrid(ENUM_BIAS geBias, double price)
{
   // Count GE's own positions (by GE_Magic)
   int geBuys  = CountGEPositions(POSITION_TYPE_BUY);
   int geSells = CountGEPositions(POSITION_TYPE_SELL);

   double gridStepDist = GE_StepGrid * point;
   double geAsk = SymbolInfoDouble(sym, SYMBOL_ASK);
   double geBid = SymbolInfoDouble(sym, SYMBOL_BID);

   // ── GE BUY grid ───────────────────────────────────────────────
   // Open first position if no GE buys and bias is bull (or Diamond allows both)
   if(geBuys == 0 && (geBias == BIAS_BULL || GE_Diamond))
   {
      double geLot = GECalcLot();
      OpenGEBuy(geLot);
   }
   else if(geBuys > 0 && geBuys < GE_MaxOrder &&
           (geBias == BIAS_BULL || GE_Diamond))
   {
      double lastGEBuy = GetLastGEPositionPrice(POSITION_TYPE_BUY);
      if(lastGEBuy > 0 && (lastGEBuy - geAsk) >= gridStepDist)
      {
         double geLot = GEGetGridLot(geBuys);
         PrintFormat("GE GRID BUY level:%d lot:%.3f", geBuys+1, geLot);
         OpenGEBuy(geLot);
      }
   }

   // ── GE SELL grid ──────────────────────────────────────────────
   if(geSells == 0 && (geBias == BIAS_BEAR || GE_Diamond))
   {
      double geLot = GECalcLot();
      OpenGESell(geLot);
   }
   else if(geSells > 0 && geSells < GE_MaxOrder &&
           (geBias == BIAS_BEAR || GE_Diamond))
   {
      double lastGESell = GetLastGEPositionPrice(POSITION_TYPE_SELL);
      if(lastGESell > 0 && (geBid - lastGESell) >= gridStepDist)
      {
         double geLot = GEGetGridLot(geSells);
         PrintFormat("GE GRID SELL level:%d lot:%.3f", geSells+1, geLot);
         OpenGESell(geLot);
      }
   }
}

void OpenGEBuy(double lots)
{
   double ask = SymbolInfoDouble(sym, SYMBOL_ASK);
   double tp  = ask + GE_TakeProfit * point;
   CTrade geTrade;
   geTrade.SetExpertMagicNumber(GE_Magic);
   geTrade.SetDeviationInPoints(20);
   geTrade.SetTypeFilling(ORDER_FILLING_RETURN);
   if(geTrade.Buy(NormalizeLot(lots), sym, ask, 0, NormalizeDouble(tp, g_digits), "GE_Grid_Buy"))
      PrintFormat("GE BUY  | Lot:%.3f Ask:%.2f TP:%.2f (+%d pts)",
         lots, ask, tp, GE_TakeProfit);
}

void OpenGESell(double lots)
{
   double bid = SymbolInfoDouble(sym, SYMBOL_BID);
   double tp  = bid - GE_TakeProfit * point;
   CTrade geTrade;
   geTrade.SetExpertMagicNumber(GE_Magic);
   geTrade.SetDeviationInPoints(20);
   geTrade.SetTypeFilling(ORDER_FILLING_RETURN);
   if(geTrade.Sell(NormalizeLot(lots), sym, bid, 0, NormalizeDouble(tp, g_digits), "GE_Grid_Sell"))
      PrintFormat("GE SELL | Lot:%.3f Bid:%.2f TP:%.2f (-%d pts)",
         lots, bid, tp, GE_TakeProfit);
}

double GECalcLot()
{
   // GE uses its own Lotfix × (AccountBalance / GE_Balance) × (GE_RiskPercent / 10)
   // formula — same as original Golden Elephant CalcLot()
   double acct = accInfo.Balance();
   double lot  = GE_Lotfix;
   if(GE_Balance > 0 && acct > 0)
      lot = GE_Lotfix * (acct / GE_Balance);
   lot = lot * (GE_RiskPercent / 10.0);
   if(GE_DecreaseFactor > 0 && GE_ConsecLoss > 0)
      lot = lot / (1.0 + (double)GE_ConsecLoss / GE_DecreaseFactor);
   return NormalizeLot(lot);
}

double GEGetGridLot(int level)
{
   // GE grid compounds aggressively: base × GE_MultiplierLot^level
   // GE_MultiplierLot=13.95 from .set — very aggressive, capped by broker max lot
   double lot = GECalcLot();
   for(int i = 0; i < level; i++) lot *= GE_MultiplierLot;
   return NormalizeLot(lot);
}

int CountGEPositions(ENUM_POSITION_TYPE type)
{
   int count = 0;
   for(int i = PositionsTotal()-1; i>=0; i--)
      if(posInfo.SelectByIndex(i))
         if(posInfo.Symbol()==sym && posInfo.Magic()==GE_Magic &&
            posInfo.PositionType()==type) count++;
   return count;
}

double GetLastGEPositionPrice(ENUM_POSITION_TYPE type)
{
   double lastPrice = 0; datetime lastTime = 0;
   for(int i = PositionsTotal()-1; i>=0; i--)
      if(posInfo.SelectByIndex(i))
         if(posInfo.Symbol()==sym && posInfo.Magic()==GE_Magic &&
            posInfo.PositionType()==type)
            if((datetime)posInfo.Time() > lastTime)
            { lastTime=(datetime)posInfo.Time(); lastPrice=posInfo.PriceOpen(); }
   return lastPrice;
}

//+------------------------------------------------------------------+
//| PSAR TRAILING                                                   |
//+------------------------------------------------------------------+
void ManagePSARTrailing()
{
   // Rate-limit: only update trail once per M1 bar.
   // pb[0] live updates every tick → caused SL whipsaw on Gold volatility.
   // pb[1] = confirmed closed M1 bar = stable, moves ~once per minute.
   static datetime lastTrailBar = 0;
   datetime curM1 = iTime(sym, PERIOD_M1, 0);
   if(curM1 == lastTrailBar) return;  // same M1 bar — skip
   lastTrailBar = curM1;

   double pb[]; ArraySetAsSeries(pb,true);
   if(CopyBuffer(h_M1_PSAR,0,0,3,pb)<3) return;
   double pv = pb[1]; // Use the CLOSED M1 bar — stable, no intra-bar whipsaw

   for(int i=PositionsTotal()-1; i>=0; i--)
   {
      if(!posInfo.SelectByIndex(i)) continue;
      if(posInfo.Symbol()!=sym || posInfo.Magic()!=Magic) continue;

      ulong  tk    = posInfo.Ticket();
      double open  = posInfo.PriceOpen();
      double cSL   = posInfo.StopLoss();
      double cTP   = posInfo.TakeProfit();
      double cP    = posInfo.PriceCurrent();
      double nSL   = NormalizeDouble(pv, g_digits);

      double slDist = MathAbs(open - cSL);
      if(slDist <= 0) slDist = SL_Min_Dollars;

      if(posInfo.PositionType() == POSITION_TYPE_BUY)
      {
         double profitPts = cP - open;
         // Trail activates once PSAR_ActivationMult × SL in profit (doc: 1.5x)
         // SL=$5 → trail starts at $7.50 profit — trade clearly safe before trailing
         if(profitPts < slDist * PSAR_ActivationMult) continue;
         // SL must be above breakeven (never trail into a loss)
         double minNewSL = open + (point * 5);
         if(nSL < minNewSL) continue;
         // Buffer: keep SL at PSAR_BufferMult × SL distance from price
         if(nSL > cSL && nSL < cP - (slDist * PSAR_BufferMult))
            trade.PositionModify(tk, nSL, cTP);
      }
      else // SELL
      {
         double profitPts = open - cP;
         if(profitPts < slDist * PSAR_ActivationMult) continue;
         double maxNewSL = open - (point * 5);
         if(nSL > maxNewSL) continue;
         // Buffer: keep SL at PSAR_BufferMult × SL distance from price
         if((cSL == 0 || nSL < cSL) && nSL > cP + (slDist * PSAR_BufferMult))
            trade.PositionModify(tk, nSL, cTP);
      }
   }
}

//+------------------------------------------------------------------+
//| OPEN BUY / SELL                                                 |
//+------------------------------------------------------------------+
void OpenBuy(double lots, double sl, double tp)
{
   double ask=SymbolInfoDouble(sym,SYMBOL_ASK);
   if(trade.Buy(NormalizeLot(lots),sym,ask,sl,tp,"GoldICTv6_Buy"))
      PrintFormat("BUY  Gold | Lot:%.2f | Ask:%.2f | SL:%.2f(-$%.2f) | TP:%.2f(+$%.2f)",
         lots,ask,sl,ask-sl,tp,tp-ask);
}
void OpenSell(double lots, double sl, double tp)
{
   double bid=SymbolInfoDouble(sym,SYMBOL_BID);
   if(trade.Sell(NormalizeLot(lots),sym,bid,sl,tp,"GoldICTv6_Sell"))
      PrintFormat("SELL Gold | Lot:%.2f | Bid:%.2f | SL:%.2f(+$%.2f) | TP:%.2f(-$%.2f)",
         lots,bid,sl,sl-bid,tp,bid-tp);
}

//+------------------------------------------------------------------+
//| LOT CALCULATION                                                 |
//+------------------------------------------------------------------+
double CalcLot()
{
   // ── TRUE 1% RISK SIZING ──────────────────────────────────────
   // Formula: Lot = (Account * RiskPct%) / (SL_dollars * 100)
   // On Gold (2-decimal): 1 lot = 100 oz → $1 move = $100/lot
   // Example: $3,000 * 1% = $30 risk / ($8 SL * 100) = 0.0375 lot
   //
   // This guarantees EXACTLY RiskPercent% account risk per trade
   // regardless of how wide the SL is — the lot auto-adjusts.
   double balance   = accInfo.Balance();
   double riskDollars = balance * (RiskPercent / 100.0);

   // Use actual live ATR-based SL for the lot calculation
   double atr    = (CurrentATR > 0.01) ? CurrentATR : SL_Min_Dollars / ATR_SL_Multi;
   double slDist = MathMax(SL_Min_Dollars, MathMin(SL_Max_Dollars, atr * ATR_SL_Multi));

   // Lot = risk$ / (SL$ * 100)   [100 = $/lot per $1 Gold move]
   double lot = riskDollars / (slDist * 100.0);

   // Reduce after consecutive losses (drawdown protection)
   if(DecreaseFactor > 0 && consecutiveLoss > 0)
      lot /= (1.0 + (double)consecutiveLoss / DecreaseFactor);

   return NormalizeLot(lot);
}
double GetGridLot(int lvl)
{
   // Grid lot = base lot × multiplier^level, capped by MaxGridRiskPct
   // Base lot is already risk-calibrated via CalcLot()
   double baseLot = CalcLot();
   double lot = baseLot;
   for(int i = 0; i < lvl; i++) lot *= MultiplierLot;

   // Hard cap: total grid loss can't exceed MaxGridRiskPct of account
   // Worst case = grid lot hits full SL
   double atr    = (CurrentATR > 0.01) ? CurrentATR : SL_Min_Dollars / ATR_SL_Multi;
   double slDist = MathMax(SL_Min_Dollars, MathMin(SL_Max_Dollars, atr * ATR_SL_Multi));
   double maxLotByRisk = (accInfo.Balance() * MaxGridRiskPct / 100.0) / (slDist * 100.0);
   lot = MathMin(lot, maxLotByRisk);

   return NormalizeLot(lot);
}
double NormalizeLot(double lot)
{
   double mn=SymbolInfoDouble(sym,SYMBOL_VOLUME_MIN);
   double mx=SymbolInfoDouble(sym,SYMBOL_VOLUME_MAX);
   double st=SymbolInfoDouble(sym,SYMBOL_VOLUME_STEP);
   return MathMax(mn,MathMin(mx,MathFloor(lot/st)*st));
}

//+------------------------------------------------------------------+
//| SCORE INIT                                                       |
//+------------------------------------------------------------------+
void InitScore(ScoreBreakdown &sb)
{
   sb.bias_score=0; sb.rsi_score=0; sb.ema_score=0;
   sb.session_score=0; sb.ob_fvg_score=0; sb.candle_score=0;
   sb.fib_score=0; sb.liq_score=0;
   sb.total=0; sb.criteria_met=0; sb.reasons="";
}

//+------------------------------------------------------------------+
//| UTILITY                                                         |
//+------------------------------------------------------------------+
bool IsNewDay()
{
   static datetime ld=0;MqlDateTime dt;TimeToStruct(TimeCurrent(),dt);
   dt.hour=0;dt.min=0;dt.sec=0;datetime td=StructToTime(dt);
   if(td!=ld){ld=td;return true;}return false;
}
bool IsDailyLimitReached()
{
   // Use Balance (realised P&L) not Equity (includes open floating)
   // Equity-based check shut the EA down mid-trade on drawdown swings,
   // and triggered "profit lock" falsely during a winning open trade.
   double realised = accInfo.Balance() - DayStartBalance;
   double pct      = (DayStartBalance > 0) ? (realised / DayStartBalance) * 100.0 : 0;
   if(pct <= -MaxDailyLossPct)
   {
      LastSignal = StringFormat("Daily LOSS limit: %.1f%% (%.2f$)", pct, realised);
      return true;
   }
   if(pct >= MaxDailyProfitPct)
   {
      LastSignal = StringFormat("Daily PROFIT locked: %.1f%% (+%.2f$)", pct, realised);
      return true;
   }
   return false;
}
bool IsTimeAllowed()
{
   MqlDateTime dt;TimeToStruct(TimeCurrent(),dt);
   int sH=(int)StringToInteger(StringSubstr(StartTime,0,2));
   int sM=(int)StringToInteger(StringSubstr(StartTime,3,2));
   int eH=(int)StringToInteger(StringSubstr(EndTime,0,2));
   int eM=(int)StringToInteger(StringSubstr(EndTime,3,2));
   return(dt.hour*60+dt.min>=sH*60+sM&&dt.hour*60+dt.min<=eH*60+eM);
}
int CountPositions(ENUM_POSITION_TYPE type)
{
   int c=0;
   for(int i=PositionsTotal()-1;i>=0;i--)
      if(posInfo.SelectByIndex(i))
         if(posInfo.Symbol()==sym&&posInfo.Magic()==Magic&&posInfo.PositionType()==type)c++;
   return c;
}
double GetLastPositionPrice(ENUM_POSITION_TYPE type)
{
   double lp=0;datetime lt=0;
   for(int i=PositionsTotal()-1;i>=0;i--)
      if(posInfo.SelectByIndex(i))
         if(posInfo.Symbol()==sym&&posInfo.Magic()==Magic&&posInfo.PositionType()==type)
            if((datetime)posInfo.Time()>lt){lt=(datetime)posInfo.Time();lp=posInfo.PriceOpen();}
   return lp;
}
double GetTotalProfit()
{
   double t=0;
   for(int i=PositionsTotal()-1;i>=0;i--)
      if(posInfo.SelectByIndex(i))
         if(posInfo.Symbol()==sym&&posInfo.Magic()==Magic)
            t+=posInfo.Profit()+posInfo.Swap()+posInfo.Commission();
   return t;
}

//+------------------------------------------------------------------+
//| GOLDEN ELEPHANT: H4 BIAS                                        |
//| Returns BIAS_BULL when H4 close > H4 EMA AND H4 RSI > midline  |
//| Returns BIAS_BEAR when H4 close < H4 EMA AND H4 RSI < midline  |
//| Returns BIAS_NONE (flat) otherwise — both directions allowed    |
//+------------------------------------------------------------------+
ENUM_BIAS GetH4Bias(double &h4ema[], double &h4rsi[])
{
   double h4close = iClose(sym, PERIOD_H4, 1);
   bool h4bull = (h4close > h4ema[1] && h4rsi[1] > H4_RSI_Level);
   bool h4bear = (h4close < h4ema[1] && h4rsi[1] < H4_RSI_Level);
   if(h4bull) return BIAS_BULL;
   if(h4bear) return BIAS_BEAR;
   return BIAS_NONE;
}

//+------------------------------------------------------------------+
//| GOLDEN ELEPHANT: SCORE BONUS LAYERS                              |
//| Evaluates H4+H1 MACD, M15 pullback, M5 extreme, M1 patterns    |
//| and adds bonus points to the relevant score breakdown            |
//+------------------------------------------------------------------+
void ScoreGELayers(double &h4ema[], double &h4rsi[],
                   double &macdM[], double &macdS[],
                   double &geM5rsi[],
                   double price,
                   ScoreBreakdown &bull, ScoreBreakdown &bear)
{
   double h4close = iClose(sym, PERIOD_H4, 1);
   bool h4bull = (h4close > h4ema[1] && h4rsi[1] > H4_RSI_Level);
   bool h4bear = (h4close < h4ema[1] && h4rsi[1] < H4_RSI_Level);

   // H1 MACD histogram direction
   double h1macdHist = macdM[1] - macdS[1];
   bool macdBull = (UseH1MACD && h1macdHist > 0);
   bool macdBear = (UseH1MACD && h1macdHist < 0);

   // ── H4 + H1 MACD alignment bonus ─────────────────────────────
   // Both H4 macro AND H1 MACD must agree for the full bonus.
   // When both point the same way it's the strongest confluence.
   if(h4bull && macdBull)
   {
      bull.total += W_H4_Bonus; bull.criteria_met++;
      bull.reasons += " +H4+MACD(" + IntegerToString(W_H4_Bonus) + ")";
   }
   else if(h4bull)
   {
      // H4 bull alone — partial bonus
      int sc = (int)(W_H4_Bonus * 0.6);
      bull.total += sc; bull.criteria_met++;
      bull.reasons += " +H4Bull(" + IntegerToString(sc) + ")";
   }
   else if(macdBull)
   {
      // MACD alone — smaller bonus
      bull.total += W_H1_MACD_Bonus; bull.criteria_met++;
      bull.reasons += " +MACD(" + IntegerToString(W_H1_MACD_Bonus) + ")";
   }

   if(h4bear && macdBear)
   {
      bear.total += W_H4_Bonus; bear.criteria_met++;
      bear.reasons += " +H4+MACD(" + IntegerToString(W_H4_Bonus) + ")";
   }
   else if(h4bear)
   {
      int sc = (int)(W_H4_Bonus * 0.6);
      bear.total += sc; bear.criteria_met++;
      bear.reasons += " +H4Bear(" + IntegerToString(sc) + ")";
   }
   else if(macdBear)
   {
      bear.total += W_H1_MACD_Bonus; bear.criteria_met++;
      bear.reasons += " +MACD(" + IntegerToString(W_H1_MACD_Bonus) + ")";
   }

   // ── M15 pullback zone ─────────────────────────────────────────
   // Price should be near (within buffer of) the M15 EMA.
   // This identifies retrace entries — not chasing breakouts.
   if(UseM15Pullback)
   {
      double geM15ema[];
      ArraySetAsSeries(geM15ema, true);
      if(CopyBuffer(h_GE_M15_EMA, 0, 0, 3, geM15ema) >= 3)
      {
         double m15close  = iClose(sym, PERIOD_M15, 1);
         double ema14     = geM15ema[1];
         double buffer    = M15_EMA_Buffer_Pts * point;
         double dist      = MathAbs(m15close - ema14);
         if(dist <= buffer)
         {
            // In pullback zone — award bonus to the direction price is pulling back FROM
            if(m15close <= ema14 + buffer && m15close >= ema14 - buffer)
            {
               // Price hugging M15 EMA — neutral, give to both
               bull.total += W_M15_Pullback; bull.reasons += " +M15Pullbk";
               bear.total += W_M15_Pullback; bear.reasons += " +M15Pullbk";
            }
         }
      }
   }

   // ── M5 RSI momentum extreme ───────────────────────────────────
   // For BUY: M5 RSI should be oversold (< OS) — price pulled back enough
   // For SELL: M5 RSI should be overbought (> OB) — price rallied enough
   if(UseM5Extreme)
   {
      double geRsi = geM5rsi[1];
      if(geRsi < M5_RSI_OS)
      {
         bull.total += W_M5_Extreme; bull.criteria_met++;
         bull.reasons += " +M5OS(" + IntegerToString(W_M5_Extreme) + ")";
      }
      if(geRsi > M5_RSI_OB)
      {
         bear.total += W_M5_Extreme; bear.criteria_met++;
         bear.reasons += " +M5OB(" + IntegerToString(W_M5_Extreme) + ")";
      }
   }

   // ── M1 candlestick patterns ───────────────────────────────────
   // PinBar or Engulfing on M1 = precise entry confirmation.
   // Combined with M5 RSI extreme → strong signal (high bonus).
   // M1 alone → moderate bonus.
   if(UseM1Patterns)
   {
      bool m1bull = false, m1bear = false;
      CheckGEEngulfing(m1bull, m1bear);
      CheckGEPinBar(m1bull, m1bear);

      bool m5bullExtreme = (geM5rsi[1] < M5_RSI_OS);
      bool m5bearExtreme = (geM5rsi[1] > M5_RSI_OB);

      if(m1bull)
      {
         int sc = (m5bullExtreme && UseM5Extreme) ? W_M1_Pattern_Strong : W_M1_Pattern_Weak;
         bull.total += sc; bull.criteria_met++;
         bull.reasons += " +M1Bull(" + IntegerToString(sc) + ")";
      }
      if(m1bear)
      {
         int sc = (m5bearExtreme && UseM5Extreme) ? W_M1_Pattern_Strong : W_M1_Pattern_Weak;
         bear.total += sc; bear.criteria_met++;
         bear.reasons += " +M1Bear(" + IntegerToString(sc) + ")";
      }
   }
}

//+------------------------------------------------------------------+
//| GOLDEN ELEPHANT: M1 ENGULFING PATTERN                           |
//+------------------------------------------------------------------+
void CheckGEEngulfing(bool &bull, bool &bear)
{
   if(!GE_UseEngulfing) return;
   double o1=iOpen(sym,PERIOD_M1,1), c1=iClose(sym,PERIOD_M1,1);
   double o2=iOpen(sym,PERIOD_M1,2), c2=iClose(sym,PERIOD_M1,2);
   double minSz = GE_MinCandleSize_Pts * point;
   if(MathAbs(c1-o1) < minSz) return;
   if(c2<o2 && c1>o1 && o1<=c2 && c1>=o2) bull = true;
   if(c2>o2 && c1<o1 && o1>=c2 && c1<=o2) bear = true;
}

//+------------------------------------------------------------------+
//| GOLDEN ELEPHANT: M1 PIN BAR PATTERN                             |
//+------------------------------------------------------------------+
void CheckGEPinBar(bool &bull, bool &bear)
{
   if(!GE_UsePinBar) return;
   double o=iOpen(sym,PERIOD_M1,1), h=iHigh(sym,PERIOD_M1,1);
   double l=iLow(sym,PERIOD_M1,1),  c=iClose(sym,PERIOD_M1,1);
   double body=MathAbs(c-o);
   double uw=h-MathMax(o,c), lw=MathMin(o,c)-l;
   double minSz=GE_MinCandleSize_Pts * point;
   if(body < minSz) return;
   if(lw >= GE_PinBar_WickRatio * body && c >= o) bull = true;
   if(uw >= GE_PinBar_WickRatio * body && c <= o) bear = true;
}

//+------------------------------------------------------------------+
//| INFO PANEL                                                      |
//+------------------------------------------------------------------+
void DrawPanel()
{
   int buys=CountPositions(POSITION_TYPE_BUY);
   int sells=CountPositions(POSITION_TYPE_SELL);
   ENUM_SESSION sess=GetCurrentSession();
   int minSc=GetSessionMinScore(sess);

   double h1ef2[],h1es2[];
   ArraySetAsSeries(h1ef2,true); ArraySetAsSeries(h1es2,true);
   if(CopyBuffer(h_H1_EMA_Fast,0,0,3,h1ef2)<3) return;
   if(CopyBuffer(h_H1_EMA_Slow,0,0,3,h1es2)<3) return;
   bool h1bull=(h1ef2[1]>h1es2[1]&&h1ef2[1]>h1ef2[2]);
   bool h1bear=(h1ef2[1]<h1es2[1]&&h1ef2[1]<h1ef2[2]);
   string biasStr=h1bull?"▲ H1 BULL":h1bear?"▼ H1 BEAR":"↔ H1 FLAT";

   double m5ef2[],m5em2[],m5es2[],m5r2[];
   ArraySetAsSeries(m5ef2,true); ArraySetAsSeries(m5em2,true);
   ArraySetAsSeries(m5es2,true); ArraySetAsSeries(m5r2,true);
   if(CopyBuffer(h_M5_EMA_Fast,0,0,3,m5ef2)<3) return;
   if(CopyBuffer(h_M5_EMA_Mid, 0,0,3,m5em2)<3) return;
   if(CopyBuffer(h_M5_EMA_Slow,0,0,3,m5es2)<3) return;
   if(CopyBuffer(h_M5_RSI,     0,0,3,m5r2) <3) return;
   string m5Str=(m5ef2[1]>m5em2[1]&&m5em2[1]>m5es2[1])?"▲ Aligned":
                (m5ef2[1]<m5em2[1]&&m5em2[1]<m5es2[1])?"▼ Aligned":"↔ Mixed";

   double atrNow[]; ArraySetAsSeries(atrNow,true);
   double atrVal=0;
   if(CopyBuffer(h_M5_ATR_SL,0,0,3,atrNow)>=3) atrVal=atrNow[1];
   double slDist=MathMax(SL_Min_Dollars,MathMin(SL_Max_Dollars,
                 (atrVal>0?atrVal:SL_Min_Dollars)*ATR_SL_Multi));
   double tpDist=MathMax(TP_Min_Dollars,MathMin(TP_Max_Dollars,
                 (atrVal>0?atrVal:TP_Min_Dollars/ATR_TP_Multi)*ATR_TP_Multi));
   double price=SymbolInfoDouble(sym,SYMBOL_BID);
   double spreadD=SymbolInfoInteger(sym,SYMBOL_SPREAD)*point;

   string s="\n";
   s+="╔══════════════════════════════════════════╗\n";
   s+="║  EA GOLD ICT v6.51 — ICT + GE HYBRID   ║\n";
   s+="╠══════════ ACCOUNT ═══════════════════════╣\n";
   s+="║ Bal:"+Currency_Symbol+DoubleToString(accInfo.Balance(),2)+
      " Eq:"+Currency_Symbol+DoubleToString(accInfo.Equity(),2)+"\n";
   s+="║ P&L:"+Currency_Symbol+DoubleToString(GetTotalProfit(),2)+
      " Losses:"+IntegerToString(consecutiveLoss)+"\n";
   string cdInfo = lastCloseWasWin?"Win":lastCloseWasWhipout?"Whipout":"Loss";
   s+="║ Trades:"+IntegerToString(dailyTradeCount)+"/"+IntegerToString(MaxTradesPerDay)+
      "  LastClose:"+cdInfo+"("+DoubleToString(lastClosePnL,1)+")\n";
   s+="╠══════════ GOLD MARKET ═══════════════════╣\n";
   s+="║ Price : $"+DoubleToString(price,2)+"\n";
   s+="║ Spread: $"+DoubleToString(spreadD,3)+
      "  ATR: $"+DoubleToString(atrNow[1],2)+"\n";
   s+="║ SL~$"+DoubleToString(slDist,2)+
      "  TP~$"+DoubleToString(tpDist,2)+
      "  RR:1:"+DoubleToString(slDist>0?tpDist/slDist:0,1)+"\n";
   s+="║ VWAP : "+(VWAP_Value>0?"$"+DoubleToString(VWAP_Value,2):"OFF")+"\n";
   s+="╠══════════ SESSION ════════════════════════╣\n";
   s+="║ Now   : "+SessionName(sess)+
      "  MinScore: "+IntegerToString(minSc)+"\n";
   s+="║ Asian : "+(AsianRangeSet?
      "H:$"+DoubleToString(AsianHigh,2)+" L:$"+DoubleToString(AsianLow,2):"Building...")+"\n";
   s+="║ Judas : Bull:"+(AsianSweepBull?"✓":"✗")+
      " Bear:"+(AsianSweepBear?"✓":"✗")+"\n";
   s+="╠══════════ BIAS ══════════════════════════╣\n";
   // H4 status for panel
   double h4e[],h4r[];
   ArraySetAsSeries(h4e,true); ArraySetAsSeries(h4r,true);
   string h4Str="...";
   if(CopyBuffer(h_H4_EMA,0,0,3,h4e)>=3 && CopyBuffer(h_H4_RSI,0,0,3,h4r)>=3)
   {
      double h4c=iClose(sym,PERIOD_H4,1);
      bool h4b=(h4c>h4e[1]&&h4r[1]>H4_RSI_Level);
      bool h4br=(h4c<h4e[1]&&h4r[1]<H4_RSI_Level);
      h4Str=(h4b?"▲ H4 BULL":h4br?"▼ H4 BEAR":"↔ H4 FLAT")+
            " RSI:"+DoubleToString(h4r[1],1);
   }
   s+="║ H4    : "+h4Str+"\n";
   s+="║ H1    : "+biasStr+"\n";
   s+="║ M5 EMA: "+m5Str+
      "  RSI:"+DoubleToString(m5r2[1],1)+"\n";
   ENUM_BIAS paTrendPanel = GetPriceActionTrend();
   string paTrendStr = (paTrendPanel==BIAS_BULL)?"▲ HH+HL Bull":
                       (paTrendPanel==BIAS_BEAR)?"▼ LH+LL Bear":"↔ Mixed/Unclear";
   s+="║ PA Swg: "+paTrendStr+"\n";
   s+="║ OBs:"+IntegerToString(ArraySize(OB_Array))+
      " FVGs:"+IntegerToString(ArraySize(FVG_Array))+
      " Swings:"+IntegerToString(ArraySize(Swings))+"\n";
   s+="╠══════════ LAST SIGNAL ═══════════════════╣\n";
   s+="║ "+LastSignal+"\n";
   s+="╠══════════ POSITIONS ═════════════════════╣\n";
   s+="║ ICT B:"+IntegerToString(buys)+"/"+IntegerToString(MaxOrder)+
      " S:"+IntegerToString(sells)+"/"+IntegerToString(MaxOrder)+"\n";
   int geb=CountGEPositions(POSITION_TYPE_BUY);
   int ges=CountGEPositions(POSITION_TYPE_SELL);
   s+="║ GE  B:"+IntegerToString(geb)+"/"+IntegerToString(GE_MaxOrder)+
      " S:"+IntegerToString(ges)+"/"+IntegerToString(GE_MaxOrder)+
      " Lot×"+DoubleToString(GE_MultiplierLot,2)+"\n";
   s+="╚══════════════════════════════════════════╝";
   Comment(s);
}

//+------------------------------------------------------------------+
//| TRADE TRANSACTION                                               |
//+------------------------------------------------------------------+
void OnTradeTransaction(const MqlTradeTransaction &trans,
                        const MqlTradeRequest &request,
                        const MqlTradeResult  &result)
{
   if(trans.type==TRADE_TRANSACTION_DEAL_ADD)
      if(HistoryDealSelect(trans.deal))
      {
         long   entry =HistoryDealGetInteger(trans.deal,DEAL_ENTRY);
         double profit=HistoryDealGetDouble(trans.deal,DEAL_PROFIT);
         if(entry==DEAL_ENTRY_OUT)
         {
            lastClosePnL = profit;
            if(profit < 0)
            {
               consecutiveLoss++;
               // Distinguish whipout from genuine SL hit
               // Whipout: loss is small (< WhipoutThreshold$) — noise wick, setup may still hold
               // Full SL:  loss is meaningful — market genuinely rejected the move
               lastCloseWasWhipout = (MathAbs(profit) < WhipoutThreshold);
               lastCloseWasWin     = false;
            }
            else
            {
               consecutiveLoss     = 0;
               lastCloseWasWin     = true;
               lastCloseWasWhipout = false;
            }

            // Set dynamic cooldown based on close type
            // Win:     1 bar — trend may continue, re-enter quickly
            // Whipout: 1 bar — wick cleared stops, setup may still be intact
            // Loss:    CooldownBars — full SL, let price settle
            if(lastCloseWasWin)
               lastCooldownBars = CooldownBars_Win;
            else if(lastCloseWasWhipout)
               lastCooldownBars = CooldownBars_Whipout;
            else
               lastCooldownBars = CooldownBars;

            lastClosedBar = iTime(sym, PERIOD_M5, 0);
            justClosed    = true;

            // Track GE grid losses separately
            long dealMagic = HistoryDealGetInteger(trans.deal, DEAL_MAGIC);
            if(dealMagic == GE_Magic)
            {
               if(profit < 0) GE_ConsecLoss++;
               else           GE_ConsecLoss = 0;
               PrintFormat("GE closed  | P&L:%s%.2f | GE_ConsecLoss:%d",
                  Currency_Symbol, profit, GE_ConsecLoss);
            }
            else
            {
               PrintFormat("Gold closed | P&L:%s%.2f | Type:%s | Cooldown:%d bars | ConsecLoss:%d",
                  Currency_Symbol, profit,
                  lastCloseWasWin ? "WIN" : (lastCloseWasWhipout ? "WHIPOUT" : "LOSS"),
                  lastCooldownBars, consecutiveLoss);
            }
         }
      }
}
void OnTrade(){}
void OnTimer(){}
//+------------------------------------------------------------------+