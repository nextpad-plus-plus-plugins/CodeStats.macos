// CodeStats — macOS (Nextpad++) port
// Original Windows plugin: "Code::Stats" for Notepad++ by p0358 (BSD 3-Clause),
// itself based on notepadpp-WakaTime by Alan Hamlett.
// https://github.com/p0358/notepadpp-CodeStats
//
// A Code::Stats (https://codestats.net) XP tracker. It counts editing activity
// per programming language, accumulates "XP" per language into a pulse, and
// periodically POSTs that pulse to the Code::Stats API
// (https://codestats.net/api/my/pulses, header X-API-Token, JSON body
// {coded_at, xps:[{language, xp}, ...]}).
//
// The *logic* is ported faithfully from the C#/.NET source (CodeStatsPackage.cs,
// Pulse.cs, ConfigFile.cs, Constants.cs); only the platform layer changes:
//
//   C#/.NET                                  macOS / Cocoa
//   ─────────────────────────────────────    ──────────────────────────────────
//   System.Net.Http.HttpClient (pulse)        NSURLSession data task
//   WebClient (stats/version/ext-mapping)     NSURLSession  (stats report only;
//                                              the network update of the ext
//                                              mapping + version check are
//                                              intentionally dropped — see notes)
//   System.Timers.Timer (10 s, AutoReset      dispatch_after on the main queue
//     = false, restarted on each activity)     with a coalescing token
//   ConcurrentQueue<Pulse>                     std::deque<Pulse> guarded by a
//                                              std::mutex
//   GetPrivateProfileString / Write… (INI)     a tiny INI reader/writer over the
//                                              same CodeStats.ini keys/sections
//   System.Web.Script.Serialization            hand-built JSON (the body shape is
//     (JavaScriptSerializer)                    trivial and fixed)
//   System.Windows.Forms SettingsForm /        programmatic AppKit modal NSWindow
//     ApiKeyForm                                (same fields, same persistence)
//   NPPM_ADDTOOLBARICON  (HBITMAP)             NPPM_ADDTOOLBARICON_FORDARKMODE
//                                              (host loads toolbar.png/_dark)
//   ::SendMessage(scintilla / npp, …)          nppData._sendMessage(handle, …)
//   MessageBox                                 NSAlert
//   ShellExecute(url)                          -[NSWorkspace openURL:]
//
// COUNTING RULE (verbatim from CodeStatsPackage.OnNotification): once Notepad++
// is "started" (NPPN_READY), every SCN_CHARADDED counts +1 XP (an inserted char),
// and every SCN_MODIFIED carrying (SC_PERFORMED_USER | SC_MOD_DELETETEXT) counts
// +1 XP (a user delete). Nothing is counted before NPPN_READY, so the burst of
// SC_MOD_INSERTTEXT fired while files are loaded at startup is ignored — exactly
// like the original.
//
// HOST NOTES:
//   • The original's live status-bar counter ("✎C::S <n> | <lang>") IS ported:
//     the host routes NPPM_SETSTATUSBAR to a dedicated middle status-bar field.
//     Windows appends NPPM_GETLANGUAGEDESC ("C++ source file") — answered by
//     host 1.1.5+ and used here too; on older hosts (message returns 0) we
//     append the Code::Stats language name instead (the language the XP is
//     actually credited to). Refreshed on activity, NPPN_READY,
//     NPPN_LANGCHANGED and NPPN_BUFFERACTIVATED.
//   • The original fetched an updated extension_mapping.json and did a plugin
//     self-update version check over the network on every launch. Both are
//     non-essential convenience/telemetry and are omitted in the port; the
//     bundled extension_mapping.json (shipped verbatim in resources/) is used.
//   • Anonymous usage stats ("stats" pref, default on) ARE ported (NSURLSession
//     GET to the same report URL) and can be turned off in Settings, matching
//     the original opt-out.

#include "NppPluginInterfaceMac.h"
#include "Scintilla.h"
#import <Cocoa/Cocoa.h>

#include <dlfcn.h>
#include <cstring>
#include <deque>
#include <map>
#include <mutex>
#include <string>
#include <vector>

// ─────────────────────────────────────────────────────────────────────────────
// Constants (mirror Constants.cs)
// ─────────────────────────────────────────────────────────────────────────────
static const char *PLUGIN_NAME   = "Code::Stats";
static const char *PLUGIN_VERSION = "1.0.1";                 // our macOS release lineage
static const char *API_ENDPOINT  = "https://codestats.net/api/";
static const int   kPulseFrequencyMs = 10000;                // CodeStatsPackage.pulseFrequency

// Windows L_* language ids we map (canonical, returned by NPPM_GETCURRENTLANGTYPE).
// Values per Notepad++ menuCmdID.h; only the ones the original's LEXER_LANGUAGE
// switch handles are listed.
enum {
    L_TEXT = 0, L_PHP, L_C, L_CPP, L_CS, L_OBJC, L_JAVA, L_RC, L_HTML, L_XML,
    L_MAKEFILE, L_PASCAL, L_BATCH, L_INI, L_ASCII, L_USER, L_ASP, L_SQL, L_VB,
    L_JS_legacy, L_CSS, L_PERL, L_PYTHON, L_LUA, L_TEX, L_FORTRAN, L_BASH,
    L_FLASH, L_NSIS, L_TCL, L_LISP, L_SCHEME, L_ASM, L_DIFF, L_PROPS,
    L_PS, L_RUBY, L_SMALLTALK, L_VHDL, L_KIX, L_AU3, L_CAML, L_ADA, L_VERILOG,
    L_MATLAB, L_HASKELL, L_INNO, L_SEARCHRESULT, L_CMAKE, L_YAML, L_COBOL,
    L_GUI4CLI, L_D, L_POWERSHELL, L_R, L_JSP, L_COFFEESCRIPT, L_JSON,
    L_JAVASCRIPT, L_FORTRAN_77, L_BAANC, L_SREC, L_IHEX, L_TEHEX, L_SWIFT,
    L_ASN1, L_AVS, L_BLITZBASIC, L_PUREBASIC, L_FREEBASIC, L_CSOUND, L_ERLANG,
    L_ESCRIPT, L_FORTH, L_LATEX, L_MMIXAL, L_NIM, L_NNCRONTAB, L_OSCRIPT,
    L_REBOL, L_REGISTRY, L_RUST, L_SPICE, L_TXT2TAGS, L_VISUALPROLOG,
    L_TYPESCRIPT, L_JSON5, L_MSSQL, L_GDSCRIPT, L_HOLLYWOOD, L_GOLANG,
    L_RAKU, L_TOML, L_SAS, L_EXTERNAL
};

namespace {

// ── plugin-wide state ────────────────────────────────────────────────────────
NppData  nppData;
FuncItem funcItem[3];

bool gNppStarted = false;                 // == nppStarted (set true on NPPN_READY)
bool gShuttingDown = false;

// Settings (== CodeStatsPackage fields, loaded from CodeStats.ini)
std::string gApiKey;
std::string gApiUrl;                      // empty → use API_ENDPOINT
std::string gProxy;
std::string gGuid;
bool gDebug = false;
bool gStats = true;
bool gReportedStats = false;
bool gShownInvalidTokenMessage = false;

// Detection order (== Constants.DetectionType / ConfigFile.DetectionOrder)
enum class DetectionType { EXTENSION_MAPPING, LEXER_LANGUAGE, CUSTOM_MAPPING };
bool gUseExtensionMapping = true;
bool gUseLexerLanguage = true;
bool gUseCustomMapping = false;
DetectionType gDetectionPriority = DetectionType::EXTENSION_MAPPING;
std::vector<DetectionType> gDetectionOrder;

// Mapping tables
std::map<std::string, std::string> gExtensionMapping;        // bundled extension_mapping.json
std::map<std::string, std::string> gCustomExtensionMapping;  // user CodeStatsCustomExtensionMapping.json

// Live pulse accounting (== currentPulse / currentCount / pulseQueue)
struct XpObj { std::string language; long xp; };
struct Pulse { std::string coded_at; std::vector<XpObj> xps; };

std::mutex gMutex;                        // guards the structures below
Pulse gCurrentPulse;                      // currentPulse
long gCurrentCount = 0;                   // currentCount (live counter)
std::deque<Pulse> gPulseQueue;            // pulseQueue
NSTimeInterval gLastActivity = 0;         // _lastActivity (epoch seconds)
NSTimeInterval gLastPulse = 0;            // _lastPulse
int64_t gTimerToken = 0;                  // coalescing token for the 10 s timer
bool gFlushInFlight = false;              // a send is currently running

// ── ISO-8601 timestamp with offset (== DateTime.Now.ToString("…K")) ──────────
std::string nowIso8601() {
    @autoreleasepool {
        NSDateFormatter *f = [[NSDateFormatter alloc] init];
        f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        // "K" in .NET → ISO 8601 offset like +02:00; ISO8601DateFormatter gives that.
        f.dateFormat = @"yyyy-MM-dd'T'HH:mm:ssZZZZZ";
        return std::string([[f stringFromDate:[NSDate date]] UTF8String]);
    }
}

NSTimeInterval nowEpoch() { return [[NSDate date] timeIntervalSince1970]; }

// ── platform helpers ─────────────────────────────────────────────────────────
intptr_t app(uint32_t msg, uintptr_t wp = 0, intptr_t lp = 0) {
    return nppData._sendMessage(nppData._nppHandle, msg, wp, lp);
}

std::string configDir() {
    char dir[2048];
    dir[0] = '\0';
    app(NPPM_GETPLUGINSCONFIGDIR, sizeof(dir) - 1, (intptr_t)dir);
    @autoreleasepool {
        NSString *d = [NSString stringWithUTF8String:dir];
        if (d.length == 0)
            d = [NSHomeDirectory() stringByAppendingPathComponent:@".nextpad++/plugins/Config"];
        [[NSFileManager defaultManager] createDirectoryAtPath:d
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
        return std::string([d UTF8String]);
    }
}

std::string iniFilePath()      { return configDir() + "/CodeStats.ini"; }
std::string customMapPath()    { return configDir() + "/CodeStatsCustomExtensionMapping.json"; }
std::string pendingPulsesPath(){ return configDir() + "/CodeStatsPendingPulses.json"; }

// Directory holding the bundled resources (dylib dir + /resources).
std::string resourceDir() {
    Dl_info info;
    if (dladdr((const void *)&resourceDir, &info) && info.dli_fname) {
        std::string p(info.dli_fname);
        size_t s = p.find_last_of('/');
        return (s == std::string::npos ? std::string(".") : p.substr(0, s)) + "/resources";
    }
    return "resources";
}

// ── tiny INI reader/writer over CodeStats.ini (== NativeMethods.*PrivateProfile)
// Parses "[section]\nkey=value" honoring the [settings] / [detection_order]
// sections the original uses. Values are stored/read raw (trimmed on read).
std::string iniTrim(const std::string &s) {
    size_t a = s.find_first_not_of(" \t\r\n");
    if (a == std::string::npos) return "";
    size_t b = s.find_last_not_of(" \t\r\n");
    return s.substr(a, b - a + 1);
}

std::map<std::string, std::map<std::string, std::string>> iniReadAll(const std::string &path) {
    std::map<std::string, std::map<std::string, std::string>> ini;
    @autoreleasepool {
        NSString *p = [NSString stringWithUTF8String:path.c_str()];
        NSString *content = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:nil];
        if (!content) return ini;
        std::string section;
        for (NSString *rawLine in [content componentsSeparatedByCharactersInSet:
                                   [NSCharacterSet newlineCharacterSet]]) {
            std::string line = iniTrim(std::string([rawLine UTF8String]));
            if (line.empty() || line[0] == ';' || line[0] == '#') continue;
            if (line.front() == '[' && line.back() == ']') {
                section = iniTrim(line.substr(1, line.size() - 2));
                continue;
            }
            size_t eq = line.find('=');
            if (eq == std::string::npos) continue;
            std::string key = iniTrim(line.substr(0, eq));
            std::string val = iniTrim(line.substr(eq + 1));
            ini[section][key] = val;
        }
    }
    return ini;
}

void iniWriteAll(const std::string &path,
                 const std::map<std::string, std::map<std::string, std::string>> &ini) {
    std::string out;
    // Keep a stable, human section order matching the original file.
    const char *order[] = { "settings", "detection_order" };
    std::vector<std::string> sections;
    for (const char *s : order) if (ini.count(s)) sections.push_back(s);
    for (const auto &kv : ini) {
        bool known = false;
        for (const char *s : order) if (kv.first == s) known = true;
        if (!known) sections.push_back(kv.first);
    }
    for (const std::string &sec : sections) {
        out += "[" + sec + "]\n";
        auto it = ini.find(sec);
        if (it != ini.end())
            for (const auto &kvp : it->second)
                out += kvp.first + "=" + kvp.second + "\n";
        out += "\n";
    }
    @autoreleasepool {
        NSString *p = [NSString stringWithUTF8String:path.c_str()];
        NSData *d = [NSData dataWithBytes:out.data() length:out.size()];
        [d writeToFile:p atomically:YES];
    }
}

bool parseBool(const std::string &s, bool dflt) {
    std::string l;
    for (char c : s) l += (char)tolower((unsigned char)c);
    if (l == "true" || l == "1" || l == "yes")  return true;
    if (l == "false" || l == "0" || l == "no")  return false;
    return dflt;
}
std::string boolStr(bool b) { return b ? "true" : "false"; }

std::string newGuid() {
    @autoreleasepool {
        return std::string([[[NSUUID UUID] UUIDString] lowercaseString].UTF8String);
    }
}

// ── detection-order derivation (== ConfigFile.GetDetectionOrder) ─────────────
void refreshDetectionOrder() {
    gDetectionOrder.clear();
    if (gUseCustomMapping)
        gDetectionOrder.push_back(DetectionType::CUSTOM_MAPPING);
    if (gUseExtensionMapping && gUseLexerLanguage) {
        if (gDetectionPriority == DetectionType::LEXER_LANGUAGE) {
            gDetectionOrder.push_back(DetectionType::LEXER_LANGUAGE);
            gDetectionOrder.push_back(DetectionType::EXTENSION_MAPPING);
        } else {
            gDetectionOrder.push_back(DetectionType::EXTENSION_MAPPING);
            gDetectionOrder.push_back(DetectionType::LEXER_LANGUAGE);
        }
    } else {
        if (gUseExtensionMapping) gDetectionOrder.push_back(DetectionType::EXTENSION_MAPPING);
        if (gUseLexerLanguage)    gDetectionOrder.push_back(DetectionType::LEXER_LANGUAGE);
    }
}

// ── settings load/save (== ConfigFile.Read / Save + GetSettings) ─────────────
void loadSettings() {
    auto ini = iniReadAll(iniFilePath());
    auto &s = ini["settings"];
    auto &d = ini["detection_order"];

    gApiKey = s.count("api_key") ? s["api_key"] : "";
    gApiUrl = s.count("api_url") ? s["api_url"] : "";
    gProxy  = s.count("proxy")   ? s["proxy"]   : "";
    gStats  = s.count("stats")   ? parseBool(s["stats"], true) : true;
    gDebug  = s.count("debug")   ? parseBool(s["debug"], false) : false;
    gGuid   = (s.count("guid") && !s["guid"].empty()) ? s["guid"] : newGuid();

    gUseExtensionMapping = d.count("use_extension_mapping") ? parseBool(d["use_extension_mapping"], true) : true;
    gUseLexerLanguage    = d.count("use_lexer_language")    ? parseBool(d["use_lexer_language"], true)    : true;
    gUseCustomMapping    = d.count("use_custom_mapping")    ? parseBool(d["use_custom_mapping"], false)   : false;
    if (d.count("priority")) {
        int p = atoi(d["priority"].c_str());
        gDetectionPriority = (p == (int)DetectionType::LEXER_LANGUAGE)
                           ? DetectionType::LEXER_LANGUAGE : DetectionType::EXTENSION_MAPPING;
    } else {
        gDetectionPriority = DetectionType::EXTENSION_MAPPING;
    }
    refreshDetectionOrder();
}

void saveSettings() {
    auto ini = iniReadAll(iniFilePath());   // preserve any unknown keys
    auto &s = ini["settings"];
    auto &d = ini["detection_order"];

    if (!iniTrim(gApiKey).empty()) s["api_key"] = iniTrim(gApiKey);
    // api_url: blank if default/empty, else trimmed (== ConfigFile.Save)
    if (gApiUrl == API_ENDPOINT || iniTrim(gApiUrl).empty()) s["api_url"] = "";
    else s["api_url"] = iniTrim(gApiUrl);
    s["stats"] = boolStr(gStats);
    s["guid"]  = gGuid;
    s["proxy"] = iniTrim(gProxy);
    s["debug"] = boolStr(gDebug);

    d["use_extension_mapping"] = boolStr(gUseExtensionMapping);
    d["use_lexer_language"]    = boolStr(gUseLexerLanguage);
    d["priority"] = std::to_string((int)gDetectionPriority);
    d["use_custom_mapping"]    = boolStr(gUseCustomMapping);

    iniWriteAll(iniFilePath(), ini);
}

// ── JSON map loader (flat string→string), used for the extension mappings ────
std::map<std::string, std::string> loadJsonStringMap(const std::string &path) {
    std::map<std::string, std::string> out;
    @autoreleasepool {
        NSData *data = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:path.c_str()]];
        if (!data) return out;
        // The Windows resource file starts with a UTF-8 BOM; strip it before
        // parsing so the mapping can never silently come back empty.
        if (data.length >= 3) {
            const unsigned char *b = (const unsigned char *)data.bytes;
            if (b[0] == 0xEF && b[1] == 0xBB && b[2] == 0xBF)
                data = [data subdataWithRange:NSMakeRange(3, data.length - 3)];
        }
        NSError *err = nil;
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
        if (![obj isKindOfClass:[NSDictionary class]]) return out;
        for (NSString *k in (NSDictionary *)obj) {
            id v = ((NSDictionary *)obj)[k];
            if ([v isKindOfClass:[NSString class]])
                out[std::string([k UTF8String])] = std::string([(NSString *)v UTF8String]);
        }
    }
    return out;
}

void loadExtensionMapping()        { gExtensionMapping = loadJsonStringMap(resourceDir() + "/extension_mapping.json"); }
void loadCustomExtensionMapping()  { gCustomExtensionMapping = loadJsonStringMap(customMapPath()); }

// ── current file / language helpers (== GetCurrentFile / GetCurrentLangType) ──
std::string currentFilePath() {
    char buff[2048]; buff[0] = '\0';
    intptr_t r = app(NPPM_GETFULLCURRENTPATH, sizeof(buff) - 1, (intptr_t)buff);
    if (r == -1) return "";
    return std::string(buff);
}

int currentLangType() {
    int t = L_TEXT;
    app(NPPM_GETCURRENTLANGTYPE, 0, (intptr_t)&t);
    return t;
}

// LEXER_LANGUAGE → Code::Stats name (verbatim from GetLangName switch).
std::string lexerLanguageName(int langType, bool *found) {
    *found = true;
    switch (langType) {
        case L_ADA:          return "Ada";
        case L_ASM:          return "Assembler";
        case L_ASP:          return "ASP";
        case L_AU3:          return "AutoIt";
        case L_BASH:         return "Shell Script";
        case L_BATCH:        return "Batch";
        case L_C:            return "C";
        case L_CAML:         return "Caml";
        case L_CMAKE:        return "CMake";
        case L_COBOL:        return "COBOL";
        case L_COFFEESCRIPT: return "CoffeeScript";
        case L_CPP:          return "C++";
        case L_CS:           return "C#";
        case L_CSS:          return "CSS";
        case L_D:            return "D";
        case L_DIFF:         return "Diff";
        case L_FLASH:        return "Flash";
        case L_FORTRAN:      return "Fortran";
        case L_FORTRAN_77:   return "Fortran";
        case L_GUI4CLI:      return "Gui4Cli";
        case L_HASKELL:      return "Haskell";
        case L_HTML:         return "HTML";
        case L_INI:          return "Ini";
        case L_INNO:         return "INNO";
        case L_JAVA:         return "Java";
        case L_JAVASCRIPT:   return "JavaScript";
        case L_JS_legacy:    return "JavaScript";
        case L_JSON:         return "JSON";
        case L_JSP:          return "JSP";
        case L_KIX:          return "KIXtart";
        case L_LISP:         return "LISP";
        case L_LUA:          return "Lua";
        case L_MAKEFILE:     return "Makefile";
        case L_MATLAB:       return "Matlab";
        case L_NSIS:         return "NSIS";
        case L_OBJC:         return "Objective-C";
        case L_PASCAL:       return "Pascal";
        case L_PERL:         return "Perl";
        case L_PHP:          return "PHP";
        case L_POWERSHELL:   return "PowerShell";
        case L_PROPS:        return "Properties";
        case L_PS:           return "PostScript";
        case L_PYTHON:       return "Python";
        case L_R:            return "R";
        case L_RC:           return "Resource";
        case L_RUBY:         return "Ruby";
        case L_SCHEME:       return "Scheme";
        case L_SMALLTALK:    return "Smalltalk";
        case L_SQL:          return "SQL";
        case L_TCL:          return "TCL";
        case L_TEX:          return "TeX";
        case L_VB:           return "Visual Basic";
        case L_VERILOG:      return "Verilog";
        case L_VHDL:         return "VHDL";
        case L_XML:          return "XML";
        case L_YAML:         return "YAML";
        default: *found = false; return "";
    }
}

// GetCurrentLanguage() — verbatim port (DetectionOrder loop, "Plain text" fallback).
std::string currentCodeStatsLanguage() {
    int langType = currentLangType();
    std::string file = currentFilePath();
    std::string ext;
    {   // Path.GetExtension(...).TrimStart('.')
        size_t slash = file.find_last_of("/\\");
        std::string name = (slash == std::string::npos) ? file : file.substr(slash + 1);
        size_t dot = name.find_last_of('.');
        if (dot != std::string::npos && dot + 1 < name.size()) ext = name.substr(dot + 1);
    }

    bool found = false;
    std::string language;

    for (DetectionType method : gDetectionOrder) {
        switch (method) {
            case DetectionType::CUSTOM_MAPPING:
                if (!ext.empty()) {
                    auto it = gCustomExtensionMapping.find(ext);
                    if (it != gCustomExtensionMapping.end()) { language = it->second; found = true; }
                    else found = false;
                }
                break;
            case DetectionType::EXTENSION_MAPPING:
                if (!ext.empty()) {
                    auto it = gExtensionMapping.find(ext);
                    if (it != gExtensionMapping.end()) { language = it->second; found = true; }
                    else found = false;
                }
                break;
            case DetectionType::LEXER_LANGUAGE:
                language = lexerLanguageName(langType, &found);
                break;
        }
        if (found) break;
    }

    if (!found || iniTrim(language).empty()) language = "Plain text";
    return language;
}

// ── pulse model ops (== Pulse.addXpForLanguage / isEmpty) ────────────────────
void pulseAddXp(Pulse &p, const std::string &lang, long xp) {
    for (auto &x : p.xps) {
        if (x.language == lang) { x.xp += xp; p.coded_at = nowIso8601(); return; }
    }
    p.xps.push_back(XpObj{ lang, xp });
    p.coded_at = nowIso8601();
}
bool pulseEmpty(const Pulse &p) { return p.xps.empty(); }

std::string jsonEscape(const std::string &in) {
    std::string out;
    for (unsigned char c : in) {
        switch (c) {
            case '"':  out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\b': out += "\\b";  break;
            case '\f': out += "\\f";  break;
            case '\n': out += "\\n";  break;
            case '\r': out += "\\r";  break;
            case '\t': out += "\\t";  break;
            default:
                if (c < 0x20) { char b[8]; snprintf(b, sizeof(b), "\\u%04x", c); out += b; }
                else out += (char)c;
        }
    }
    return out;
}

std::string serializePulse(const Pulse &p) {
    std::string j = "{\"coded_at\":\"" + jsonEscape(p.coded_at) + "\",\"xps\":[";
    for (size_t i = 0; i < p.xps.size(); ++i) {
        if (i) j += ",";
        j += "{\"language\":\"" + jsonEscape(p.xps[i].language) + "\",\"xp\":" + std::to_string(p.xps[i].xp) + "}";
    }
    j += "]}";
    return j;
}

// ── pending-pulse dump/restore (== ConfigFile pending-pulses file) ───────────
void dumpPendingPulses(const std::vector<Pulse> &pulses) {
    if (pulses.empty()) return;
    std::string j = "[";
    for (size_t i = 0; i < pulses.size(); ++i) { if (i) j += ","; j += serializePulse(pulses[i]); }
    j += "]";
    @autoreleasepool {
        NSData *d = [NSData dataWithBytes:j.data() length:j.size()];
        [d writeToFile:[NSString stringWithUTF8String:pendingPulsesPath().c_str()] atomically:YES];
    }
}

void restorePendingPulses() {
    @autoreleasepool {
        NSString *path = [NSString stringWithUTF8String:pendingPulsesPath().c_str()];
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (!data) return;
        NSError *err = nil;
        id arr = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
        if ([arr isKindOfClass:[NSArray class]]) {
            std::lock_guard<std::mutex> lock(gMutex);
            for (id po in (NSArray *)arr) {
                if (![po isKindOfClass:[NSDictionary class]]) continue;
                Pulse p;
                id ca = ((NSDictionary *)po)[@"coded_at"];
                if ([ca isKindOfClass:[NSString class]]) p.coded_at = std::string([(NSString *)ca UTF8String]);
                id xps = ((NSDictionary *)po)[@"xps"];
                if ([xps isKindOfClass:[NSArray class]]) {
                    for (id xo in (NSArray *)xps) {
                        if (![xo isKindOfClass:[NSDictionary class]]) continue;
                        id l = ((NSDictionary *)xo)[@"language"];
                        id x = ((NSDictionary *)xo)[@"xp"];
                        XpObj xp; xp.language = [l isKindOfClass:[NSString class]] ? std::string([(NSString *)l UTF8String]) : "Plain text";
                        xp.xp = [x respondsToSelector:@selector(longValue)] ? [x longValue] : 0;
                        p.xps.push_back(xp);
                    }
                }
                if (!pulseEmpty(p)) gPulseQueue.push_back(p);
            }
        }
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    }
}

// ── pulse endpoint URL (== ProcessPendingPulses URL building) ────────────────
std::string pulseUrl(bool *usesCustom) {
    std::string url;
    if (iniTrim(gApiUrl).empty()) { url = API_ENDPOINT; *usesCustom = false; }
    else { url = gApiUrl; *usesCustom = true; }
    // if (!URL.EndsWith("my/pulses")) URL += "my/pulses";
    const std::string suffix = "my/pulses";
    if (url.size() < suffix.size() ||
        url.compare(url.size() - suffix.size(), suffix.size(), suffix) != 0)
        url += suffix;
    return url;
}

// ── status bar (== UpdateStatusbar) ──────────────────────────────────────────
// "✎C::S <count> | <language>". Windows appends NPPM_GETLANGUAGEDESC ("C++
// source file"; UDL buffers answer "User Defined language file - <name>").
// Host 1.1.5+ implements it (returns the UTF-8 byte length; lParam NULL is a
// length-only probe); older hosts return 0 for the unknown message and we
// keep appending the Code::Stats language the XP is credited to, as before.
// Only re-sent when the text changes, like the original's
// _lastStatusBarDocTypeText guard. Main thread only.
std::string hostLanguageDesc() {
    int type = -1;
    app(NPPM_GETCURRENTLANGTYPE, 0, (intptr_t)&type);
    if (type < 0) return {};
    const intptr_t len = app(NPPM_GETLANGUAGEDESC, (uintptr_t)type, 0);
    if (len <= 0 || len >= 1024) return {};   // 0 = old host or unknown id
    char buf[1024] = {0};
    if (app(NPPM_GETLANGUAGEDESC, (uintptr_t)type, (intptr_t)buf) <= 0) return {};
    return std::string(buf);
}

std::string gLastStatusText;

void updateStatusbar() {
    if (gShuttingDown) return;
    long count;
    { std::lock_guard<std::mutex> lock(gMutex); count = gCurrentCount; }
    std::string lang = hostLanguageDesc();                 // Windows parity (1.1.5+)
    if (iniTrim(lang).empty()) lang = currentCodeStatsLanguage();   // old-host fallback
    std::string text = "\xE2\x9C\x8E" "C::S " + std::to_string(count);   // ✎
    if (!iniTrim(lang).empty()) text += " | " + lang;
    if (text != gLastStatusText)
        app(NPPM_SETSTATUSBAR, 0 /*STATUSBAR_DOC_TYPE*/, (intptr_t)text.c_str());
    gLastStatusText = text;
}

void showAlert(NSString *title, NSString *msg) {
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            NSAlert *a = [[NSAlert alloc] init];
            a.alertStyle = NSAlertStyleWarning;
            a.messageText = title ?: @"Code::Stats";
            a.informativeText = msg ?: @"";
            [a addButtonWithTitle:@"OK"];
            [a runModal];
        }
    });
}

// Forward decl (settings dialog opener).
void openSettingsDialog();

// ── EnoughTimePassed (verbatim) ──────────────────────────────────────────────
bool enoughTimePassed(NSTimeInterval now) {
    double f = kPulseFrequencyMs / 1000.0;
    return gLastActivity < (now - f) && gLastPulse < (now - f);
}

// Move the live current pulse onto the queue (== FlushCurrentPulseIfNeeded).
// Caller must hold gMutex.
void flushCurrentPulseLocked() {
    if (!pulseEmpty(gCurrentPulse)) {
        gPulseQueue.push_back(gCurrentPulse);
        gCurrentPulse = Pulse();
        gCurrentCount = 0;
    }
}

// One synchronous POST of a single pulse via NSURLSession.
// Returns: 0 = ok, 1 = retryable error (requeue), 2 = cancelled (requeue & stop).
int sendOnePulse(const Pulse &p, long *outStatus) {
    *outStatus = 0;
    @autoreleasepool {
        bool usesCustom = false;
        std::string urlStr = pulseUrl(&usesCustom);
        NSURL *url = [NSURL URLWithString:[NSString stringWithUTF8String:urlStr.c_str()]];
        if (!url) return 1;

        NSMutableURLRequest *req =
            [NSMutableURLRequest requestWithURL:url
                                    cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                timeoutInterval:60.0];
        req.HTTPMethod = @"POST";
        NSString *ua = [NSString stringWithFormat:@"code-stats-notepadpp/%s", PLUGIN_VERSION];
        [req setValue:ua forHTTPHeaderField:@"User-Agent"];
        [req setValue:@"*/*" forHTTPHeaderField:@"Accept"];
        [req setValue:[NSString stringWithUTF8String:gApiKey.c_str()] forHTTPHeaderField:@"X-API-Token"];
        [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        std::string body = serializePulse(p);
        req.HTTPBody = [NSData dataWithBytes:body.data() length:body.size()];

        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        // Honor an explicit proxy "host:port" (best-effort; full auth-proxy parsing
        // from the original is uncommon on macOS and omitted).
        if (!iniTrim(gProxy).empty()) {
            // Strip an optional scheme and any user:pass@; take host:port.
            std::string pr = iniTrim(gProxy);
            size_t at = pr.find('@'); if (at != std::string::npos) pr = pr.substr(at + 1);
            size_t sch = pr.find("://"); if (sch != std::string::npos) pr = pr.substr(sch + 3);
            size_t colon = pr.rfind(':');
            if (colon != std::string::npos) {
                std::string host = pr.substr(0, colon);
                int port = atoi(pr.substr(colon + 1).c_str());
                if (!host.empty() && port > 0) {
                    cfg.connectionProxyDictionary = @{
                        @"HTTPSEnable": @YES,
                        @"HTTPSProxy": [NSString stringWithUTF8String:host.c_str()],
                        @"HTTPSPort": @(port),
                        @"HTTPEnable": @YES,
                        @"HTTPProxy": [NSString stringWithUTF8String:host.c_str()],
                        @"HTTPPort": @(port),
                    };
                }
            }
        }
        NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];

        __block NSData *outData = nil; __block NSURLResponse *outResp = nil; __block NSError *outErr = nil;
        NSURLSessionDataTask *task =
            [session dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
                outData = d; outResp = r; outErr = e; dispatch_semaphore_signal(sem);
            }];
        [task resume];
        dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
        [session finishTasksAndInvalidate];

        NSHTTPURLResponse *http = [outResp isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)outResp : nil;
        long status = http ? (long)http.statusCode : 0;
        *outStatus = status;
        std::string respText = (outData && outData.length)
            ? std::string((const char *)outData.bytes, outData.length) : "";

        if (outErr && !http) return 1;   // transport failure → requeue

        if (status >= 200 && status < 300) {
            // require "ok" or "success" in the body (== original)
            if (respText.find("\"ok\"") == std::string::npos &&
                respText.find("success") == std::string::npos)
                return 1;
            gLastPulse = nowEpoch();
            return 0;
        }

        // Error responses with specific user-facing handling.
        if (status == 403) {
            if (!gShownInvalidTokenMessage) {
                gShownInvalidTokenMessage = true;
                showAlert(@"Code::Stats – error 403",
                          @"Could not pulse. Please make sure you entered a valid API token in "
                          @"Code::Stats settings.\nAll recorded XP from this session will be lost "
                          @"if you do not provide the correct API token!");
            }
            return 1;
        }
        if (status == 404 && usesCustom) {
            showAlert(@"Code::Stats – error 404",
                      @"Could not pulse. Invalid API endpoint URL. Please make sure you entered a "
                      @"valid API URL in Code::Stats settings or delete the value altogether to "
                      @"restore the default.");
            return 1;
        }
        return 1;
    }
}

// Drain the queue (== ProcessPendingPulses), off the main thread.
void processPendingPulsesAsync() {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        if (iniTrim(gApiKey).empty()) return;          // "No API token - cannot pulse!"

        for (;;) {
            Pulse p;
            {
                std::lock_guard<std::mutex> lock(gMutex);
                if (gPulseQueue.empty()) { gFlushInFlight = false; break; }
                p = gPulseQueue.front();
                gPulseQueue.pop_front();
            }
            if (pulseEmpty(p)) continue;

            long status = 0;
            int rc = sendOnePulse(p, &status);
            if (rc != 0) {
                // Requeue at the front and stop (matches "Requeue, since we failed").
                {
                    std::lock_guard<std::mutex> lock(gMutex);
                    gPulseQueue.push_front(p);
                    gFlushInFlight = false;
                }
                dispatch_async(dispatch_get_main_queue(), ^{ updateStatusbar(); });
                return;
            }
        }
        // Queue drained (== the original's UpdateStatusbar after ProcessPendingPulses).
        dispatch_async(dispatch_get_main_queue(), ^{ updateStatusbar(); });
    });
}

// The 10 s timer body (== ProcessPulses elapsed handler).
void timerFired() {
    NSTimeInterval now = nowEpoch();
    bool somethingToSend;
    {
        std::lock_guard<std::mutex> lock(gMutex);
        somethingToSend = !pulseEmpty(gCurrentPulse) || !gPulseQueue.empty();
        if (!somethingToSend) return;
    }
    if (!enoughTimePassed(now)) {
        // restart the timer (== timer.Start())
        int64_t mine = ++gTimerToken;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)kPulseFrequencyMs * NSEC_PER_MSEC),
                       dispatch_get_main_queue(), ^{ if (mine == gTimerToken && !gShuttingDown) timerFired(); });
        return;
    }
    {
        std::lock_guard<std::mutex> lock(gMutex);
        flushCurrentPulseLocked();
        if (gFlushInFlight) return;
        gFlushInFlight = true;
    }
    updateStatusbar();   // currentCount was reset by the flush
    processPendingPulsesAsync();
}

void startOrRestartTimer() {
    int64_t mine = ++gTimerToken;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)kPulseFrequencyMs * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{ if (mine == gTimerToken && !gShuttingDown) timerFired(); });
}

// HandleActivity() — verbatim: +1 XP for the current language, restart the timer.
void handleActivity() {
    if (!gNppStarted || gShuttingDown) return;
    std::string lang = currentCodeStatsLanguage();
    {
        std::lock_guard<std::mutex> lock(gMutex);
        gCurrentCount += 1;
        pulseAddXp(gCurrentPulse, lang, 1);
        gLastActivity = nowEpoch();
    }
    updateStatusbar();   // == UpdateStatusbar() right after currentCount += 1
    startOrRestartTimer();
}

// ── anonymous usage stats report (== ReportStats), opt-out via gStats ────────
void reportStats() {
    if (!gStats || gReportedStats) return;
    @autoreleasepool {
        std::string guid = gGuid;
        std::string ver  = PLUGIN_VERSION;
        int nppVer = (int)app(NPPM_GETNPPVERSION, 0, 0);
        NSString *urlStr = [NSString stringWithFormat:
            @"https://p0358.net/codestats/report.php?pluginver=%s&cid=%s&editorname=notepadpp"
             "&editorver=%d&is64process=true&is64sys=true&osverstr=macOS&osbuild=0",
            ver.c_str(), guid.c_str(), nppVer];
        NSURL *url = [NSURL URLWithString:urlStr];
        if (!url) return;
        NSURLSession *session = [NSURLSession sessionWithConfiguration:
                                 [NSURLSessionConfiguration ephemeralSessionConfiguration]];
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
        [req setValue:[NSString stringWithFormat:@"code-stats-notepadpp/%s", ver.c_str()]
            forHTTPHeaderField:@"User-Agent"];
        NSURLSessionDataTask *t = [session dataTaskWithRequest:req
            completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
                if (d) {
                    std::string s((const char *)d.bytes, d.length);
                    if (s.find("ok") != std::string::npos) gReportedStats = true;
                }
                [session finishTasksAndInvalidate];
            }];
        [t resume];
    }
}

// ── cleanup on shutdown (== PluginCleanUp) ───────────────────────────────────
void pluginCleanUp() {
    gNppStarted = false;
    gShuttingDown = true;
    ++gTimerToken;   // cancel any pending timer

    // Flush the current pulse into the queue.
    std::vector<Pulse> remaining;
    {
        std::lock_guard<std::mutex> lock(gMutex);
        flushCurrentPulseLocked();
    }

    // Best-effort: try to send what we can synchronously (we're on shutdown).
    if (!iniTrim(gApiKey).empty()) {
        for (;;) {
            Pulse p;
            {
                std::lock_guard<std::mutex> lock(gMutex);
                if (gPulseQueue.empty()) break;
                p = gPulseQueue.front(); gPulseQueue.pop_front();
            }
            if (pulseEmpty(p)) continue;
            long status = 0;
            int rc = sendOnePulse(p, &status);
            if (rc != 0) { remaining.push_back(p); break; }  // stop on first failure
        }
    }
    // Anything still queued (or unsent) is dumped to disk for next launch.
    {
        std::lock_guard<std::mutex> lock(gMutex);
        for (Pulse &p : gPulseQueue) if (!pulseEmpty(p)) remaining.push_back(p);
        gPulseQueue.clear();
    }
    dumpPendingPulses(remaining);
}

// ── one-time initialization (== InitializeAsync) ─────────────────────────────
void initializeOnce() {
    loadSettings();
    loadExtensionMapping();
    loadCustomExtensionMapping();
    restorePendingPulses();

    if (gStats) reportStats();

    if (iniTrim(gApiKey).empty()) {
        // Prompt for the API token on first run (== PromptApiKey()).
        dispatch_async(dispatch_get_main_queue(), ^{ openSettingsDialog(); });
    }
}

} // namespace

// ─────────────────────────────────────────────────────────────────────────────
// Settings dialog — programmatic AppKit modal NSWindow.
// Combines the Windows ApiKeyForm + SettingsForm into one panel editing the same
// CodeStats.ini model (API token, API URL, proxy, debug, anonymous stats, and
// the language-detection order checkboxes).
// ─────────────────────────────────────────────────────────────────────────────
@interface CSSettingsController : NSObject <NSWindowDelegate>
@property(nonatomic, strong) NSWindow *window;
@property(nonatomic, strong) NSTextField *apiKeyField;
@property(nonatomic, strong) NSTextField *apiUrlField;
@property(nonatomic, strong) NSTextField *proxyField;
@property(nonatomic, strong) NSButton *statsCheck;
@property(nonatomic, strong) NSButton *debugCheck;
@property(nonatomic, strong) NSButton *extMapCheck;
@property(nonatomic, strong) NSButton *lexerCheck;
@property(nonatomic, strong) NSButton *customMapCheck;
@property(nonatomic, strong) NSButton *prioExtRadio;
@property(nonatomic, strong) NSButton *prioLexRadio;
@end

@implementation CSSettingsController

- (NSTextField *)label:(NSString *)s frame:(NSRect)f to:(NSView *)v {
    NSTextField *t = [NSTextField labelWithString:s];
    t.frame = f; [v addSubview:t]; return t;
}

- (void)build {
    const CGFloat W = 560, H = 392;
    _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, W, H)
                                          styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                                            backing:NSBackingStoreBuffered defer:NO];
    long count;
    { std::lock_guard<std::mutex> lock(gMutex); count = gCurrentCount; }
    _window.title = [NSString stringWithFormat:@"Code::Stats settings  (XP this session: %ld)", count];
    _window.delegate = self;
    _window.releasedWhenClosed = NO;
    NSView *root = _window.contentView;
    CGFloat y = H - 40;

    [self label:@"Get your API token at https://codestats.net/my/machines"
          frame:NSMakeRect(20, y, W - 40, 18) to:root];
    NSButton *site = [NSButton buttonWithTitle:@"Open codestats.net" target:self action:@selector(openSite:)];
    site.bordered = NO; site.contentTintColor = [NSColor linkColor];
    site.frame = NSMakeRect(W - 180, y - 1, 160, 20); site.alignment = NSTextAlignmentRight;
    [root addSubview:site];
    y -= 34;

    [self label:@"API token:" frame:NSMakeRect(20, y + 2, 90, 18) to:root];
    _apiKeyField = [[NSTextField alloc] initWithFrame:NSMakeRect(116, y, W - 116 - 20, 24)];
    _apiKeyField.stringValue = [NSString stringWithUTF8String:gApiKey.c_str()];
    [root addSubview:_apiKeyField];
    y -= 34;

    [self label:@"API URL:" frame:NSMakeRect(20, y + 2, 90, 18) to:root];
    _apiUrlField = [[NSTextField alloc] initWithFrame:NSMakeRect(116, y, W - 116 - 20, 24)];
    _apiUrlField.stringValue = gApiUrl.empty()
        ? [NSString stringWithUTF8String:API_ENDPOINT]
        : [NSString stringWithUTF8String:gApiUrl.c_str()];
    _apiUrlField.toolTip = @"Only change this to target another Code::Stats instance. "
                            "Clear it and Save to restore the default.";
    [root addSubview:_apiUrlField];
    y -= 34;

    [self label:@"Proxy:" frame:NSMakeRect(20, y + 2, 90, 18) to:root];
    _proxyField = [[NSTextField alloc] initWithFrame:NSMakeRect(116, y, W - 116 - 20, 24)];
    _proxyField.stringValue = [NSString stringWithUTF8String:gProxy.c_str()];
    _proxyField.placeholderString = @"host:port (optional)";
    [root addSubview:_proxyField];
    y -= 36;

    _statsCheck = [NSButton checkboxWithTitle:@"Send anonymous usage statistics" target:nil action:nil];
    _statsCheck.frame = NSMakeRect(116, y, 320, 20);
    _statsCheck.state = gStats ? NSControlStateValueOn : NSControlStateValueOff;
    [root addSubview:_statsCheck];
    y -= 26;

    _debugCheck = [NSButton checkboxWithTitle:@"Debug logging" target:nil action:nil];
    _debugCheck.frame = NSMakeRect(116, y, 320, 20);
    _debugCheck.state = gDebug ? NSControlStateValueOn : NSControlStateValueOff;
    [root addSubview:_debugCheck];
    y -= 34;

    [self label:@"Language detection:" frame:NSMakeRect(20, y, 200, 18) to:root];
    y -= 24;
    _extMapCheck = [NSButton checkboxWithTitle:@"Use file-extension mapping" target:nil action:nil];
    _extMapCheck.frame = NSMakeRect(36, y, 240, 20);
    _extMapCheck.state = gUseExtensionMapping ? NSControlStateValueOn : NSControlStateValueOff;
    [root addSubview:_extMapCheck];
    _prioExtRadio = [NSButton radioButtonWithTitle:@"priority" target:self action:@selector(prioExt:)];
    _prioExtRadio.frame = NSMakeRect(290, y, 90, 20);
    _prioExtRadio.state = (gDetectionPriority == DetectionType::EXTENSION_MAPPING) ? NSControlStateValueOn : NSControlStateValueOff;
    [root addSubview:_prioExtRadio];
    y -= 24;
    _lexerCheck = [NSButton checkboxWithTitle:@"Use lexer language" target:nil action:nil];
    _lexerCheck.frame = NSMakeRect(36, y, 240, 20);
    _lexerCheck.state = gUseLexerLanguage ? NSControlStateValueOn : NSControlStateValueOff;
    [root addSubview:_lexerCheck];
    _prioLexRadio = [NSButton radioButtonWithTitle:@"priority" target:self action:@selector(prioLex:)];
    _prioLexRadio.frame = NSMakeRect(290, y, 90, 20);
    _prioLexRadio.state = (gDetectionPriority == DetectionType::LEXER_LANGUAGE) ? NSControlStateValueOn : NSControlStateValueOff;
    [root addSubview:_prioLexRadio];
    y -= 24;
    _customMapCheck = [NSButton checkboxWithTitle:@"Use custom extension mapping (CodeStatsCustomExtensionMapping.json)" target:nil action:nil];
    _customMapCheck.frame = NSMakeRect(36, y, W - 56, 20);
    _customMapCheck.state = gUseCustomMapping ? NSControlStateValueOn : NSControlStateValueOff;
    [root addSubview:_customMapCheck];

    NSButton *ok = [NSButton buttonWithTitle:@"Save" target:self action:@selector(ok:)];
    ok.frame = NSMakeRect(W - 180, 16, 78, 30); ok.keyEquivalent = @"\r";
    [root addSubview:ok];
    NSButton *cancel = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(cancel:)];
    cancel.frame = NSMakeRect(W - 96, 16, 78, 30); cancel.keyEquivalent = @"\e";
    [root addSubview:cancel];
}

- (void)prioExt:(id)s   { _prioExtRadio.state = NSControlStateValueOn;  _prioLexRadio.state = NSControlStateValueOff; }
- (void)prioLex:(id)s   { _prioLexRadio.state = NSControlStateValueOn;  _prioExtRadio.state = NSControlStateValueOff; }
- (void)openSite:(id)s  { [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@"https://codestats.net"]]; }

- (void)ok:(id)sender {
    [_window makeFirstResponder:nil];
    gApiKey = std::string([[_apiKeyField.stringValue stringByTrimmingCharactersInSet:
                            [NSCharacterSet whitespaceCharacterSet]] UTF8String]);
    NSString *u = _apiUrlField.stringValue;
    if (u.length == 0 || [u isEqualToString:[NSString stringWithUTF8String:API_ENDPOINT]])
        gApiUrl = "";
    else
        gApiUrl = std::string([u UTF8String]);
    gProxy = std::string([_proxyField.stringValue UTF8String]);
    gStats = (_statsCheck.state == NSControlStateValueOn);
    gDebug = (_debugCheck.state == NSControlStateValueOn);
    gUseExtensionMapping = (_extMapCheck.state == NSControlStateValueOn);
    gUseLexerLanguage    = (_lexerCheck.state == NSControlStateValueOn);
    gUseCustomMapping    = (_customMapCheck.state == NSControlStateValueOn);
    gDetectionPriority   = (_prioLexRadio.state == NSControlStateValueOn)
                         ? DetectionType::LEXER_LANGUAGE : DetectionType::EXTENSION_MAPPING;
    refreshDetectionOrder();
    saveSettings();
    loadCustomExtensionMapping();
    gShownInvalidTokenMessage = false;
    if (gStats && !gReportedStats) reportStats();
    [NSApp stopModal];
}

- (void)cancel:(id)sender { [NSApp stopModal]; }
- (void)windowWillClose:(NSNotification *)n { [NSApp stopModal]; }

- (void)run {
    [self build];
    [_window center];
    [NSApp runModalForWindow:_window];
    [_window orderOut:nil];
}
@end

namespace {
void openSettingsDialog() {
    @autoreleasepool {
        CSSettingsController *c = [[CSSettingsController alloc] init];
        [c run];
    }
}

// Menu command: open settings (== "Code::Stats settings" / SettingsPopup).
void cmdSettings() { openSettingsDialog(); }

// Menu command: show the live counter (the original used the status bar, which
// is a host no-op on macOS — surface it via an alert instead).
void cmdShowStatus() {
    @autoreleasepool {
        long count; { std::lock_guard<std::mutex> lock(gMutex); count = gCurrentCount; }
        size_t queued; { std::lock_guard<std::mutex> lock(gMutex); queued = gPulseQueue.size(); }
        std::string lang = currentCodeStatsLanguage();
        NSString *msg = [NSString stringWithFormat:
            @"XP in current pulse: %ld\nQueued pulses: %zu\nCurrent language (Code::Stats): %s",
            count, queued, lang.c_str()];
        NSAlert *a = [[NSAlert alloc] init];
        a.messageText = @"Code::Stats";
        a.informativeText = msg;
        [a addButtonWithTitle:@"OK"];
        [a runModal];
    }
}

// Menu command: open the homepage.
void cmdHomepage() {
    @autoreleasepool {
        [[NSWorkspace sharedWorkspace] openURL:
            [NSURL URLWithString:@"https://github.com/p0358/notepadpp-CodeStats"]];
    }
}
} // namespace

// ─────────────────────────────────────────────────────────────────────────────
// Plugin exports
// ─────────────────────────────────────────────────────────────────────────────
extern "C" NPP_EXPORT void setInfo(NppData data) {
    nppData = data;
    memset(funcItem, 0, sizeof(funcItem));

    strncpy(funcItem[0]._itemName, "Code::Stats settings", NPP_MENU_ITEM_SIZE - 1);
    funcItem[0]._pFunc = cmdSettings;
    funcItem[0]._pShKey = nullptr;

    strncpy(funcItem[1]._itemName, "Show status (XP / language)", NPP_MENU_ITEM_SIZE - 1);
    funcItem[1]._pFunc = cmdShowStatus;
    funcItem[1]._pShKey = nullptr;

    strncpy(funcItem[2]._itemName, "Plug-in homepage", NPP_MENU_ITEM_SIZE - 1);
    funcItem[2]._pFunc = cmdHomepage;
    funcItem[2]._pShKey = nullptr;
}

extern "C" NPP_EXPORT const char *getName() { return PLUGIN_NAME; }

extern "C" NPP_EXPORT FuncItem *getFuncsArray(int *nbF) {
    *nbF = (int)(sizeof(funcItem) / sizeof(funcItem[0]));
    return funcItem;
}

extern "C" NPP_EXPORT void beNotified(SCNotification *n) {
    if (!n) return;

    switch (n->nmhdr.code) {
        case NPPN_TBMODIFICATION:
            // Register the toolbar icon (host loads toolbar.png / toolbar_dark.png).
            nppData._sendMessage(nppData._nppHandle, NPPM_ADDTOOLBARICON_FORDARKMODE,
                                 (uintptr_t)funcItem[0]._cmdID, 0);
            return;

        case NPPN_READY:
            // IMPORTANT: SC_MOD_INSERTTEXT fires for each opened file BEFORE this;
            // only start counting once we're ready (== nppStarted = true).
            gNppStarted = true;
            initializeOnce();
            updateStatusbar();           // == UpdateStatusbar() on NPPN_READY
            return;

        case NPPN_LANGCHANGED:           // == the original's NPPN_LANGCHANGED case
        case NPPN_BUFFERACTIVATED:       // macOS extra: keep the language segment
                                         // current on tab switches (the Windows
                                         // status bar is repainted by N++ itself
                                         // there; our middle field is ours alone)
            if (gNppStarted && !gShuttingDown) updateStatusbar();
            return;

        case NPPN_SHUTDOWN:
            pluginCleanUp();
            return;

        default:
            break;
    }

    if (!gNppStarted || gShuttingDown) return;

    switch (n->nmhdr.code) {
        case SCN_CHARADDED:
            // Inserted character → +1 XP (our best bet for inserts).
            handleActivity();
            break;

        case SCN_MODIFIED: {
            // User delete → +1 XP. (SC_PERFORMED_USER | SC_MOD_DELETETEXT), verbatim.
            const int userDelete = SC_PERFORMED_USER | SC_MOD_DELETETEXT;
            if ((n->modificationType & userDelete) == userDelete)
                handleActivity();
            break;
        }

        default:
            break;
    }
}

extern "C" NPP_EXPORT intptr_t messageProc(uint32_t m, uintptr_t w, intptr_t l) {
    (void)m; (void)w; (void)l;
    return 1;
}
