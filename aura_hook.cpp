// libAuraAA.so - AURA AA v4.6 injector for the Telltale engine (The Walking Dead 2, Android, libGameEngine.so, GLES2)
//
// What it does
//   1. Finds libGameEngine.so in memory and rewrites its GOT entries (glShaderSource, glCompileShader, glAttachShader,
//      glLinkProgram, glUseProgram, glDrawArrays, glDrawElements, glDeleteProgram, glDeleteShader, SDL_GL_SwapWindow).
//   2. When the engine submits the FXAA fragment shader (ScreenSpaceFX\FullScreenFXAA.fx) it replaces the source with
//      aura_aa46_twd2.fsh (read from Android/data/<package>/files/).  The engine's sampler name is parsed from the
//      original source and reused, so the engine keeps binding the scene texture itself.
//   3. Before every draw of that program it feeds the uniforms the shader needs (viewport, texel size, settings).
//   4. If the new shader does not compile / link on this GPU it retries with a lighter preset, then restores the
//      original engine shader.  The game never ends up without AA pass.
//   5. Optionally forces RenderDevice::smbFXAntialiasing = 1 (the game's own "FX anti-aliasing" switch).
//
// Build: ndk-build (armeabi-v7a).  Load: System.loadLibrary("AuraAA") after "GameEngine" (see README).
// Config: Android/data/<package>/files/AuraAA.ini   Log: Android/data/<package>/files/AuraAA.log

#include <jni.h>
#include <dlfcn.h>
#include <link.h>
#include <elf.h>
#include <pthread.h>
#include <unistd.h>
#include <time.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include <ctype.h>
#include <stdarg.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <GLES2/gl2.h>
#include <EGL/egl.h>
#include <android/log.h>

#include <string>
#include <map>
#include <vector>
#include <unordered_map>
#include <mutex>

#ifndef AURA_HOSTCHECK
static_assert(sizeof(void*) == 4, "libGameEngine.so of TWD2 is 32-bit ARM: build armeabi-v7a only");
#endif

#ifdef __LP64__
#define AU_R_SYM(i)  ELF64_R_SYM(i)
#define AU_R_TYPE(i) ELF64_R_TYPE(i)
#else
#define AU_R_SYM(i)  ELF32_R_SYM(i)
#define AU_R_TYPE(i) ELF32_R_TYPE(i)
#endif
#ifndef R_ARM_GLOB_DAT
#define R_ARM_GLOB_DAT 21
#endif
#ifndef R_ARM_JUMP_SLOT
#define R_ARM_JUMP_SLOT 22
#endif

#define TAG "AuraAA"

// ------------------------------------------------------------------------------------------------ paths / log
static std::string gDir;          // .../Android/data/<pkg>/files
static std::mutex  gLogMx;

static void LogF(const char* fmt, ...)
{
    char buf[1024];
    va_list ap; va_start(ap, fmt); vsnprintf(buf, sizeof buf, fmt, ap); va_end(ap);
    __android_log_print(ANDROID_LOG_INFO, TAG, "%s", buf);
    if (gDir.empty()) return;
    std::lock_guard<std::mutex> lk(gLogMx);
    FILE* f = fopen((gDir + "/AuraAA.log").c_str(), "a");
    if (f) { fprintf(f, "%s\n", buf); fclose(f); }
}

static bool DirExists(const std::string& p) { struct stat st; return stat(p.c_str(), &st) == 0 && S_ISDIR(st.st_mode); }

static bool FileExists(const std::string& p) { struct stat st; return stat(p.c_str(), &st) == 0 && S_ISREG(st.st_mode); }

static std::string gIniPath;

static void ResolveDir()
{
    char pkg[256] = {0};
    FILE* f = fopen("/proc/self/cmdline", "rb");
    if (f) { size_t n = fread(pkg, 1, sizeof pkg - 1, f); pkg[n] = 0; fclose(f); }
    const char* roots[] = { "/storage/emulated/0", "/sdcard", "/storage/self/primary", "/mnt/sdcard" };
    std::vector<std::string> cand;
    for (const char* r : roots) cand.push_back(std::string(r) + "/Telltale");                 // where the game keeps its data
    if (pkg[0]) for (const char* r : roots) cand.push_back(std::string(r) + "/Android/data/" + pkg + "/files");
    // 1) the folder that already holds AuraAA.ini wins
    for (auto& d : cand) if (FileExists(d + "/AuraAA.ini")) { gDir = d; gIniPath = d + "/AuraAA.ini"; return; }
    // 2) otherwise the first folder that exists (Telltale first)
    for (auto& d : cand) if (DirExists(d)) { gDir = d; gIniPath = d + "/AuraAA.ini"; return; }
    // 3) create Android/data/<pkg>/files
    if (pkg[0]) for (const char* r : roots)
    {
        std::string a2 = std::string(r) + "/Android/data/" + pkg, d = a2 + "/files";
        mkdir(a2.c_str(), 0775); mkdir(d.c_str(), 0775);
        if (DirExists(d)) { gDir = d; gIniPath = d + "/AuraAA.ini"; return; }
    }
}

static std::string ReadFile(const std::string& p)
{
    std::string s; FILE* f = fopen(p.c_str(), "rb"); if (!f) return s;
    char buf[8192]; size_t n; while ((n = fread(buf, 1, sizeof buf, f)) > 0) s.append(buf, n);
    fclose(f); return s;
}

static time_t MTime(const std::string& p) { struct stat st; return stat(p.c_str(), &st) == 0 ? st.st_mtime : 0; }

// ------------------------------------------------------------------------------------------------ config
struct Cfg
{
    bool  enabled = true, nativePass = true, replaceEngine = false, forceFXAA = false, forceLinear = true, hwPair = true, flipY = false, dump = false;
    float strength = 1.0f, sharp = 0.4f, scale = 1.0f;
    int   quality = 4, debug = 0, preset = 0;          // preset 0 = high (PCEF + dual run), 1 = medium, 2 = lite
    int   fxType = -1;
    std::string match = "fxaa";                        // case-insensitive substring of the engine FXAA fragment shader
    std::string shader = "aura_aa46_twd2.fsh";
    std::string sampler;                               // optional manual sampler name
    std::string path;                                  // optional folder for shader / log / dump
    std::map<std::string, std::string> defs;           // Define.NAME=VALUE
};
static Cfg    gCfg;
static time_t gCfgTime = 0;

static std::string Trim(const std::string& s)
{
    size_t a = 0, b = s.size();
    while (a < b && isspace((unsigned char)s[a])) ++a;
    while (b > a && isspace((unsigned char)s[b - 1])) --b;
    return s.substr(a, b - a);
}
static std::string Lower(std::string s) { for (auto& c : s) c = (char)tolower((unsigned char)c); return s; }
static bool ToBool(const std::string& v) { std::string l = Lower(v); return !(l == "0" || l == "false" || l == "off" || l == "no" || l.empty()); }

static void LoadCfg()
{
    if (gIniPath.empty()) return;
    std::string txt = ReadFile(gIniPath);
    gCfgTime = MTime(gIniPath);
    if (txt.empty()) return;                           // keep defaults
    Cfg c;
    size_t pos = 0;
    while (pos <= txt.size())
    {
        size_t e = txt.find('\n', pos); if (e == std::string::npos) e = txt.size();
        std::string ln = Trim(txt.substr(pos, e - pos)); pos = e + 1;
        if (ln.empty() || ln[0] == ';' || ln[0] == '#' || ln[0] == '[') continue;
        size_t cm = ln.find(';'); if (cm != std::string::npos) ln = Trim(ln.substr(0, cm));
        size_t eq = ln.find('='); if (eq == std::string::npos) continue;
        std::string k = Lower(Trim(ln.substr(0, eq))), v = Trim(ln.substr(eq + 1));
        if      (k == "enabled")     c.enabled = ToBool(v);
        else if (k == "forcefxaa")   c.forceFXAA = ToBool(v);
        else if (k == "nativepass")  c.nativePass = ToBool(v);
        else if (k == "replaceengine") c.replaceEngine = ToBool(v);
        else if (k == "forcelinear") c.forceLinear = ToBool(v);
        else if (k == "hwpair")      c.hwPair = ToBool(v);
        else if (k == "flipy")       c.flipY = ToBool(v);
        else if (k == "dumpshaders") c.dump = ToBool(v);
        else if (k == "strength")    c.strength = (float)atof(v.c_str());
        else if (k == "sharpness")   c.sharp = (float)atof(v.c_str());
        else if (k == "renderscale") c.scale = (float)atof(v.c_str());
        else if (k == "quality")     c.quality = atoi(v.c_str());
        else if (k == "debug")       c.debug = atoi(v.c_str());
        else if (k == "preset")      { std::string l = Lower(v); c.preset = (l == "medium" || l == "1") ? 1 : ((l == "lite" || l == "2") ? 2 : 0); }
        else if (k == "fxtype")      c.fxType = atoi(v.c_str());
        else if (k == "match")       c.match = Lower(v);
        else if (k == "shader")      c.shader = v;
        else if (k == "sampler")     c.sampler = v;
        else if (k == "path")        c.path = v;
        else if (k.compare(0, 7, "define.") == 0)
        {
            std::string name = ln.substr(7, eq - 7); name = Trim(name);
            bool ok = !name.empty(); for (char ch : name) if (!(isalnum((unsigned char)ch) || ch == '_')) ok = false;
            if (ok && !v.empty()) c.defs[name] = v;
        }
    }
    if (c.quality < 1) c.quality = 1;
    if (c.quality > 4) c.quality = 4;
    if (c.scale < 0.1f) c.scale = 0.1f;
    gCfg = c;
    if (!c.path.empty() && c.path != gDir && DirExists(c.path)) { gDir = c.path; LogF("Path= in ini: shader / log / dump folder is now %s", gDir.c_str()); }
}

// ------------------------------------------------------------------------------------------------ original GL / SDL
static void   (*o_glShaderSource)(GLuint, GLsizei, const GLchar* const*, const GLint*);
static void   (*o_glCompileShader)(GLuint);
static void   (*o_glAttachShader)(GLuint, GLuint);
static void   (*o_glLinkProgram)(GLuint);
static void   (*o_glUseProgram)(GLuint);
static void   (*o_glDrawArrays)(GLenum, GLint, GLsizei);
static void   (*o_glDrawElements)(GLenum, GLsizei, GLenum, const void*);
static void   (*o_glDeleteProgram)(GLuint);
static void   (*o_glDeleteShader)(GLuint);
static void   (*o_SDL_GL_SwapWindow)(void*);

// ------------------------------------------------------------------------------------------------ shader bookkeeping
struct ShInfo { std::string orig, sampler; int level = 0; };          // level 0 = configured preset, 1 = lite, 2 = original
struct PgInfo { GLuint fs = 0; GLint locSet = -1, locTex = -1, locPix = -1, locVp = -1, locSmp = -1; int qcap = 4; };

static std::mutex gMx;
static std::unordered_map<GLuint, ShInfo> gSh;
static std::unordered_map<GLuint, PgInfo> gPg;
static PgInfo* gCur = nullptr;                                         // current program if it is ours
static int gDumpCount = 0;
static std::string gShaderText; static time_t gShaderTime = 0;

static std::string JoinSource(GLsizei count, const GLchar* const* str, const GLint* len)
{
    std::string s;
    for (GLsizei i = 0; i < count; ++i)
    {
        if (!str[i]) continue;
        if (len && len[i] >= 0) s.append(str[i], (size_t)len[i]); else s.append(str[i]);
    }
    return s;
}

static bool ContainsNoCase(const std::string& hay, const std::string& needle)
{
    if (needle.empty()) return false;
    return Lower(hay).find(needle) != std::string::npos;
}

// first "sampler2D <name>" in the original shader (works with the engine's umed/uhi macros too)
static std::string FindSampler(const std::string& src)
{
    size_t p = 0;
    while ((p = src.find("sampler2D", p)) != std::string::npos)
    {
        size_t q = p + 9;
        while (q < src.size() && isspace((unsigned char)src[q])) ++q;
        size_t b = q;
        while (q < src.size() && (isalnum((unsigned char)src[q]) || src[q] == '_')) ++q;
        if (q > b) return src.substr(b, q - b);
        p += 9;
    }
    return "";
}

static void DumpShader(GLuint sh, GLint type, const std::string& src)
{
    if (gDir.empty() || gDumpCount >= 600) return;
    std::string d = gDir + "/AuraAADump"; mkdir(d.c_str(), 0775);
    char name[128]; snprintf(name, sizeof name, "/%04d_%s_sh%u.glsl", gDumpCount++, type == GL_FRAGMENT_SHADER ? "fs" : "vs", sh);
    FILE* f = fopen((d + name).c_str(), "wb"); if (f) { fwrite(src.data(), 1, src.size(), f); fclose(f); }
}

// level 0 = configured preset, 1 = lite fallback
static std::string BuildShader(const std::string& sampler, int level)
{
    time_t mt = MTime(gDir + "/" + gCfg.shader);
    if (gShaderText.empty() || mt != gShaderTime)
    {
        gShaderText = ReadFile(gDir + "/" + gCfg.shader); gShaderTime = mt;
        if (gShaderText.empty()) { LogF("shader file missing: %s/%s", gDir.c_str(), gCfg.shader.c_str()); return ""; }
    }
    std::map<std::string, std::string> defs = gCfg.defs;
    int preset = level >= 1 ? 2 : gCfg.preset;
    auto put = [&](const char* k, const char* v) { if (!defs.count(k)) defs[k] = v; };
    if (preset >= 1) { put("AU_PCEF", "0.0"); put("AU_DUAL_RUN", "0.0"); }
    if (preset >= 2) { put("AU_THIN_MODULE", "0.0"); put("AU_BAND_MELT", "0.0"); put("AU_ISOLATED_PIXEL", "0.0"); }

    std::string out;
    out += "#define AURA_ENGINE 1\n";
    out += "#define AURA_SAMPLER_NAME " + sampler + "\n";
    if (gCfg.flipY) out += "#define AURA_FLIPY 1\n";
    out += std::string("#define AURA_HW_PAIR ") + (gCfg.hwPair ? "1" : "0") + "\n";
    for (auto& kv : defs) out += "#define " + kv.first + " " + kv.second + "\n";
    out += "#line 1\n";
    out += gShaderText;
    return out;
}

static void SetSource(GLuint sh, const std::string& s) { const char* p = s.c_str(); o_glShaderSource(sh, 1, &p, nullptr); }

static void CompileLevel(GLuint sh, ShInfo& si)
{
    std::string src;
    if (si.level < 2) { src = BuildShader(si.sampler, si.level); if (src.empty()) si.level = 2; }
    if (si.level >= 2) src = si.orig;
    SetSource(sh, src);
    o_glCompileShader(sh);
}

// ------------------------------------------------------------------------------------------------ hooks
static void h_glShaderSource(GLuint sh, GLsizei count, const GLchar* const* str, const GLint* len)
{
    if (!gCfg.enabled || count <= 0 || !str) { o_glShaderSource(sh, count, str, len); return; }
    GLint type = 0; glGetShaderiv(sh, GL_SHADER_TYPE, &type);
    std::string src = JoinSource(count, str, len);
    {
        std::lock_guard<std::mutex> lk(gMx);
        gSh.erase(sh);
        if (gCfg.dump) DumpShader(sh, type, src);
        if (type == GL_FRAGMENT_SHADER && gCfg.replaceEngine && ContainsNoCase(src, gCfg.match))
        {
            std::string smp = gCfg.sampler.empty() ? FindSampler(src) : gCfg.sampler;
            if (!smp.empty())
            {
                std::string ours = BuildShader(smp, 0);
                if (!ours.empty())
                {
                    ShInfo si; si.orig = src; si.sampler = smp; si.level = 0;
                    gSh[sh] = si;
                    LogF("FXAA fragment shader %u replaced (sampler '%s', preset %d)", sh, smp.c_str(), gCfg.preset);
                    SetSource(sh, ours);
                    return;
                }
            }
            else LogF("FXAA shader %u matched but no sampler2D found - left untouched", sh);
        }
    }
    o_glShaderSource(sh, count, str, len);
}

static void h_glCompileShader(GLuint sh)
{
    o_glCompileShader(sh);
    std::lock_guard<std::mutex> lk(gMx);
    auto it = gSh.find(sh); if (it == gSh.end()) return;
    GLint ok = 0; glGetShaderiv(sh, GL_COMPILE_STATUS, &ok);
    while (!ok && it->second.level < 2)
    {
        char log[1024] = {0}; GLsizei n = 0; glGetShaderInfoLog(sh, sizeof log - 1, &n, log);
        LogF("compile failed (level %d): %s", it->second.level, log);
        it->second.level++;
        CompileLevel(sh, it->second);
        glGetShaderiv(sh, GL_COMPILE_STATUS, &ok);
    }
    if (ok) LogF("shader %u compiled at level %d (0 = configured, 1 = lite, 2 = original)", sh, it->second.level);
}

static void h_glAttachShader(GLuint prog, GLuint sh)
{
    o_glAttachShader(prog, sh);
    std::lock_guard<std::mutex> lk(gMx);
    if (gSh.count(sh)) { gCur = nullptr; PgInfo p; p.fs = sh; gPg[prog] = p; }
}

static void h_glLinkProgram(GLuint prog)
{
    o_glLinkProgram(prog);
    std::lock_guard<std::mutex> lk(gMx);
    auto pi = gPg.find(prog); if (pi == gPg.end()) return;
    auto si = gSh.find(pi->second.fs);
    if (si == gSh.end()) { gCur = nullptr; gPg.erase(pi); return; }
    GLint ok = 0; glGetProgramiv(prog, GL_LINK_STATUS, &ok);
    while (!ok && si->second.level < 2)
    {
        char log[1024] = {0}; GLsizei n = 0; glGetProgramInfoLog(prog, sizeof log - 1, &n, log);
        LogF("link failed (level %d): %s", si->second.level, log);
        si->second.level++;
        CompileLevel(pi->second.fs, si->second);
        o_glLinkProgram(prog);
        glGetProgramiv(prog, GL_LINK_STATUS, &ok);
    }
    gCur = nullptr;
    if (!ok || si->second.level >= 2) { gPg.erase(pi); return; }      // engine original is back in place
    PgInfo& p = pi->second;
    p.locSet = glGetUniformLocation(prog, "u_setting");
    p.locTex = glGetUniformLocation(prog, "u_texelDelta");
    p.locPix = glGetUniformLocation(prog, "u_pixelDelta");
    p.locVp  = glGetUniformLocation(prog, "u_aura_vp");
    p.locSmp = glGetUniformLocation(prog, si->second.sampler.c_str());
    int preset = si->second.level >= 1 ? 2 : gCfg.preset;
    p.qcap = preset >= 2 ? 2 : (preset == 1 ? 3 : 4);
    LogF("program %u linked with AURA AA (uniform locs set=%d tex=%d pix=%d vp=%d smp=%d)", prog, p.locSet, p.locTex, p.locPix, p.locVp, p.locSmp);
}

static void h_glUseProgram(GLuint prog)
{
    o_glUseProgram(prog);
    std::lock_guard<std::mutex> lk(gMx);
    auto it = gPg.find(prog);
    gCur = (it != gPg.end()) ? &it->second : nullptr;
}

static void MaybeReloadCfg()
{
    // live-reload the ini roughly once a second (settings only; shader / preset changes need a restart)
    static struct timespec last = {0, 0};
    struct timespec now; clock_gettime(CLOCK_MONOTONIC, &now);
    if (now.tv_sec == last.tv_sec) return;
    last = now;
    if (MTime(gIniPath) == gCfgTime) return;
    Cfg old = gCfg; LoadCfg();
    gCfg.preset = old.preset; gCfg.flipY = old.flipY; gCfg.hwPair = old.hwPair; gCfg.shader = old.shader; gCfg.match = old.match; gCfg.defs = old.defs;
}

static void PushUniforms(PgInfo& p)
{
    MaybeReloadCfg();

    GLint vp[4] = {0, 0, 0, 0}; glGetIntegerv(GL_VIEWPORT, vp);
    if (vp[2] <= 0 || vp[3] <= 0) return;
    float s = gCfg.scale;
    if (p.locVp  >= 0) glUniform4f(p.locVp, (float)vp[0], (float)vp[1], 1.0f / vp[2], 1.0f / vp[3]);
    if (p.locTex >= 0) glUniform2f(p.locTex, 1.0f / (vp[2] * s), 1.0f / (vp[3] * s));
    if (p.locPix >= 0) glUniform2f(p.locPix, 1.0f / vp[2], 1.0f / vp[3]);
    int q = gCfg.quality < p.qcap ? gCfg.quality : p.qcap;
    if (p.locSet >= 0) glUniform4f(p.locSet, gCfg.strength, (float)q, (float)gCfg.debug, gCfg.sharp);

    if (gCfg.forceLinear && p.locSmp >= 0 && gCur)
    {
        // the console FXAA pass samples the scene texture at half-texel offsets: make sure it is filtered bilinear
        GLint prog = 0; glGetIntegerv(GL_CURRENT_PROGRAM, &prog);
        GLint unit = 0, act = 0, tex = 0;
        glGetUniformiv((GLuint)prog, p.locSmp, &unit);
        glGetIntegerv(GL_ACTIVE_TEXTURE, &act);
        glActiveTexture(GL_TEXTURE0 + unit);
        glGetIntegerv(GL_TEXTURE_BINDING_2D, &tex);
        if (tex) { glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR); glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR); }
        glActiveTexture((GLenum)act);
    }
}

static void h_glDrawArrays(GLenum mode, GLint first, GLsizei count)
{
    if (gCur) { std::lock_guard<std::mutex> lk(gMx); if (gCur) PushUniforms(*gCur); }
    o_glDrawArrays(mode, first, count);
}
static void h_glDrawElements(GLenum mode, GLsizei count, GLenum type, const void* idx)
{
    if (gCur) { std::lock_guard<std::mutex> lk(gMx); if (gCur) PushUniforms(*gCur); }
    o_glDrawElements(mode, count, type, idx);
}
static void h_glDeleteProgram(GLuint prog)
{
    { std::lock_guard<std::mutex> lk(gMx); gCur = nullptr; gPg.erase(prog); }
    o_glDeleteProgram(prog);
}
static void h_glDeleteShader(GLuint sh)
{
    { std::lock_guard<std::mutex> lk(gMx); gSh.erase(sh); }
    o_glDeleteShader(sh);
}

// engine flags (exported C++ symbols of libGameEngine.so)
static unsigned char* gSmbFXAA = nullptr;   // RenderDevice::smbFXAntialiasing
static unsigned char* gFXOn = nullptr;      // T3AfterEffectManager::mFXAfterEffectsOn
static int*           gFXType = nullptr;    // RenderDevice::smFXAntialiaseType

// ------------------------------------------------------------------------------------------------ independent final pass
// Works without the engine's own FXAA effect: right before the buffer swap the finished frame is copied into a texture
// and redrawn through the AURA AA shader (all touched GL state is saved and restored, the engine's state cache stays valid).
struct NativePass
{
    bool tried = false, ok = false;
    GLuint prog = 0, tex = 0;
    GLint locSet = -1, locTex = -1, locPix = -1, locVp = -1, locSmp = -1;
    int w = 0, h = 0, level = 0;
};
static NativePass gNP;

static const char* kNativeVS = "attribute vec2 a_pos;\nvoid main(){ gl_Position = vec4(a_pos, 0.0, 1.0); }\n";

static GLuint MakeShader(GLenum type, const std::string& src)
{
    GLuint sh = glCreateShader(type);
    const char* p = src.c_str(); glShaderSource(sh, 1, &p, nullptr); glCompileShader(sh);
    GLint ok = 0; glGetShaderiv(sh, GL_COMPILE_STATUS, &ok);
    if (!ok) { char log[1024] = {0}; GLsizei n = 0; glGetShaderInfoLog(sh, sizeof log - 1, &n, log); LogF("native pass: shader compile failed: %s", log); glDeleteShader(sh); return 0; }
    return sh;
}

static bool BuildNative(int level)
{
    std::string fs = BuildShader("uTex", level);
    if (fs.empty()) return false;
    GLuint v = MakeShader(GL_VERTEX_SHADER, kNativeVS); if (!v) return false;
    GLuint f = MakeShader(GL_FRAGMENT_SHADER, fs);      if (!f) { glDeleteShader(v); return false; }
    GLuint p = glCreateProgram();
    glAttachShader(p, v); glAttachShader(p, f);
    glBindAttribLocation(p, 0, "a_pos");
    glLinkProgram(p);
    glDeleteShader(v); glDeleteShader(f);
    GLint ok = 0; glGetProgramiv(p, GL_LINK_STATUS, &ok);
    if (!ok) { char log[1024] = {0}; GLsizei n = 0; glGetProgramInfoLog(p, sizeof log - 1, &n, log); LogF("native pass: link failed: %s", log); glDeleteProgram(p); return false; }
    gNP.prog = p; gNP.level = level;
    gNP.locSet = glGetUniformLocation(p, "u_setting");
    gNP.locTex = glGetUniformLocation(p, "u_texelDelta");
    gNP.locPix = glGetUniformLocation(p, "u_pixelDelta");
    gNP.locVp  = glGetUniformLocation(p, "u_aura_vp");
    gNP.locSmp = glGetUniformLocation(p, "uTex");
    return true;
}

static void RunNativePass()
{
    if (gNP.tried && !gNP.ok) return;
    EGLSurface surf = eglGetCurrentSurface(EGL_DRAW);
    EGLDisplay dpy = eglGetCurrentDisplay();
    EGLint W = 0, H = 0;
    if (surf == EGL_NO_SURFACE || !eglQuerySurface(dpy, surf, EGL_WIDTH, &W) || !eglQuerySurface(dpy, surf, EGL_HEIGHT, &H) || W < 8 || H < 8) return;

    // ---- save state
    GLint oProg, oAB, oFB, oAct, oTex, oVP[4], oSC[4], oAttEn[16] = {0};
    GLboolean oCM[4];
    glGetIntegerv(GL_CURRENT_PROGRAM, &oProg); glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &oAB);
    glGetIntegerv(GL_FRAMEBUFFER_BINDING, &oFB); glGetIntegerv(GL_ACTIVE_TEXTURE, &oAct);
    glGetIntegerv(GL_VIEWPORT, oVP); glGetIntegerv(GL_SCISSOR_BOX, oSC); glGetBooleanv(GL_COLOR_WRITEMASK, oCM);
    GLboolean eBlend = glIsEnabled(GL_BLEND), eDepth = glIsEnabled(GL_DEPTH_TEST), eCull = glIsEnabled(GL_CULL_FACE),
              eScis = glIsEnabled(GL_SCISSOR_TEST), eSten = glIsEnabled(GL_STENCIL_TEST), eDith = glIsEnabled(GL_DITHER);
    GLint maxAtt = 8; glGetIntegerv(GL_MAX_VERTEX_ATTRIBS, &maxAtt); if (maxAtt > 16) maxAtt = 16;
    for (int i = 0; i < maxAtt; ++i) glGetVertexAttribiv(i, GL_VERTEX_ATTRIB_ARRAY_ENABLED, &oAttEn[i]);
    GLint a0Size, a0Type, a0Norm, a0Stride, a0Buf; void* a0Ptr = nullptr;
    glGetVertexAttribiv(0, GL_VERTEX_ATTRIB_ARRAY_SIZE, &a0Size); glGetVertexAttribiv(0, GL_VERTEX_ATTRIB_ARRAY_TYPE, &a0Type);
    glGetVertexAttribiv(0, GL_VERTEX_ATTRIB_ARRAY_NORMALIZED, &a0Norm); glGetVertexAttribiv(0, GL_VERTEX_ATTRIB_ARRAY_STRIDE, &a0Stride);
    glGetVertexAttribiv(0, GL_VERTEX_ATTRIB_ARRAY_BUFFER_BINDING, &a0Buf); glGetVertexAttribPointerv(0, GL_VERTEX_ATTRIB_ARRAY_POINTER, &a0Ptr);
    glActiveTexture(GL_TEXTURE0); glGetIntegerv(GL_TEXTURE_BINDING_2D, &oTex);

    // ---- build once
    if (!gNP.tried)
    {
        gNP.tried = true;
        int first = gCfg.preset >= 2 ? 1 : 0;
        for (int lv = first; lv <= 1 && !gNP.ok; ++lv) gNP.ok = BuildNative(lv);
        if (gNP.ok) { glGenTextures(1, &gNP.tex); LogF("native pass ready: %dx%d, level %d (0 = configured, 1 = lite)", (int)W, (int)H, gNP.level); }
        else LogF("native pass: could not build the shader - AURA AA inactive");
    }
    if (gNP.ok)
    {
        MaybeReloadCfg();
        glBindFramebuffer(GL_FRAMEBUFFER, 0);
        glViewport(0, 0, W, H);
        glDisable(GL_BLEND); glDisable(GL_DEPTH_TEST); glDisable(GL_CULL_FACE); glDisable(GL_SCISSOR_TEST); glDisable(GL_STENCIL_TEST); glDisable(GL_DITHER);
        glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
        glBindTexture(GL_TEXTURE_2D, gNP.tex);
        if (gNP.w != W || gNP.h != H)
        {
            glCopyTexImage2D(GL_TEXTURE_2D, 0, GL_RGB, 0, 0, W, H, 0);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR); glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE); glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
            gNP.w = W; gNP.h = H;
        }
        else glCopyTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, 0, 0, W, H);

        glUseProgram(gNP.prog);
        if (gNP.locSmp >= 0) glUniform1i(gNP.locSmp, 0);
        if (gNP.locVp  >= 0) glUniform4f(gNP.locVp, 0.0f, 0.0f, 1.0f / W, 1.0f / H);
        if (gNP.locTex >= 0) glUniform2f(gNP.locTex, 1.0f / W, 1.0f / H);
        if (gNP.locPix >= 0) glUniform2f(gNP.locPix, 1.0f / W, 1.0f / H);
        int cap = gNP.level >= 1 || gCfg.preset >= 2 ? 2 : (gCfg.preset == 1 ? 3 : 4);
        int q = gCfg.quality < cap ? gCfg.quality : cap;
        if (gNP.locSet >= 0) glUniform4f(gNP.locSet, gCfg.strength, (float)q, (float)gCfg.debug, gCfg.sharp);

        for (int i = 1; i < maxAtt; ++i) if (oAttEn[i]) glDisableVertexAttribArray(i);
        static const GLfloat tri[6] = { -1.f, -1.f, 3.f, -1.f, -1.f, 3.f };
        glBindBuffer(GL_ARRAY_BUFFER, 0);
        glEnableVertexAttribArray(0);
        glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, tri);
        glDrawArrays(GL_TRIANGLES, 0, 3);
        for (int i = 1; i < maxAtt; ++i) if (oAttEn[i]) glEnableVertexAttribArray(i);
    }

    // ---- restore state
    glBindBuffer(GL_ARRAY_BUFFER, (GLuint)a0Buf);
    glVertexAttribPointer(0, a0Size ? a0Size : 4, a0Type ? (GLenum)a0Type : GL_FLOAT, (GLboolean)a0Norm, a0Stride, a0Ptr);
    if (oAttEn[0]) glEnableVertexAttribArray(0); else glDisableVertexAttribArray(0);
    glBindBuffer(GL_ARRAY_BUFFER, (GLuint)oAB);
    glActiveTexture(GL_TEXTURE0); glBindTexture(GL_TEXTURE_2D, (GLuint)oTex); glActiveTexture((GLenum)oAct);
    glUseProgram((GLuint)oProg);
    glBindFramebuffer(GL_FRAMEBUFFER, (GLuint)oFB);
    glViewport(oVP[0], oVP[1], oVP[2], oVP[3]); glScissor(oSC[0], oSC[1], oSC[2], oSC[3]);
    glColorMask(oCM[0], oCM[1], oCM[2], oCM[3]);
    if (eBlend) glEnable(GL_BLEND); if (eDepth) glEnable(GL_DEPTH_TEST); if (eCull) glEnable(GL_CULL_FACE);
    if (eScis) glEnable(GL_SCISSOR_TEST); if (eSten) glEnable(GL_STENCIL_TEST); if (eDith) glEnable(GL_DITHER);
}

static void h_SDL_GL_SwapWindow(void* w)
{
    static int frames = 0;
    if (++frames == 1 || frames == 300) LogF("SwapWindow hook alive, frame %d, nativePass=%d enabled=%d", frames, (int)gCfg.nativePass, (int)gCfg.enabled);
    if (gCfg.enabled && gCfg.nativePass) RunNativePass();
    if (gCfg.enabled && gCfg.forceFXAA)
    {
        if (gSmbFXAA) *gSmbFXAA = 1;
        if (gFXOn) *gFXOn = 1;
        if (gFXType && gCfg.fxType >= 0) *gFXType = gCfg.fxType;
    }
    o_SDL_GL_SwapWindow(w);
}

// ------------------------------------------------------------------------------------------------ GOT patching
struct HookDef { const char* name; void* repl; void** orig; };
#define HK(n) { #n, (void*)h_##n, (void**)&o_##n }
static HookDef gHooks[] = {
    HK(glShaderSource), HK(glCompileShader), HK(glAttachShader), HK(glLinkProgram), HK(glUseProgram),
    HK(glDrawArrays), HK(glDrawElements), HK(glDeleteProgram), HK(glDeleteShader), HK(SDL_GL_SwapWindow),
};

struct Mod { uintptr_t base = 0; const ElfW(Phdr)* ph = nullptr; int n = 0; bool found = false; };
static int PhdrCb(struct dl_phdr_info* i, size_t, void* d)
{
    Mod* m = (Mod*)d;
    if (i->dlpi_name && strstr(i->dlpi_name, "libGameEngine.so")) { m->base = i->dlpi_addr; m->ph = i->dlpi_phdr; m->n = i->dlpi_phnum; m->found = true; return 1; }
    return 0;
}

struct DynInfo { uintptr_t jmprel = 0, rel = 0, symtab = 0, strtab = 0, hash = 0; size_t pltrelsz = 0, relsz = 0; };

static bool ParseDyn(const Mod& m, DynInfo& d)
{
    for (int i = 0; i < m.n; ++i)
    {
        if (m.ph[i].p_type != PT_DYNAMIC) continue;
        const ElfW(Dyn)* dyn = (const ElfW(Dyn)*)(m.base + m.ph[i].p_vaddr);
        auto fix = [&](uintptr_t p) { return p >= m.base ? p : m.base + p; };   // some linkers pre-relocate d_ptr
        for (; dyn->d_tag != DT_NULL; ++dyn)
        {
            switch (dyn->d_tag)
            {
            case DT_JMPREL:   d.jmprel   = fix(dyn->d_un.d_ptr); break;
            case DT_PLTRELSZ: d.pltrelsz = dyn->d_un.d_val; break;
            case DT_REL:      d.rel      = fix(dyn->d_un.d_ptr); break;
            case DT_RELSZ:    d.relsz    = dyn->d_un.d_val; break;
            case DT_SYMTAB:   d.symtab   = fix(dyn->d_un.d_ptr); break;
            case DT_STRTAB:   d.strtab   = fix(dyn->d_un.d_ptr); break;
            case DT_HASH:     d.hash     = fix(dyn->d_un.d_ptr); break;
            }
        }
        return d.symtab && d.strtab;
    }
    return false;
}

static int PatchTable(const Mod& m, const DynInfo& d, uintptr_t tbl, size_t sz)
{
    if (!tbl || !sz) return 0;
    const ElfW(Rel)* r = (const ElfW(Rel)*)tbl;
    size_t n = sz / sizeof(ElfW(Rel));
    const ElfW(Sym)* sym = (const ElfW(Sym)*)d.symtab;
    const char* str = (const char*)d.strtab;
    long pg = sysconf(_SC_PAGESIZE);
    int patched = 0;
    for (size_t i = 0; i < n; ++i)
    {
        unsigned type = AU_R_TYPE(r[i].r_info);
        if (type != R_ARM_JUMP_SLOT && type != R_ARM_GLOB_DAT) continue;
        const char* nm = str + sym[AU_R_SYM(r[i].r_info)].st_name;
        for (auto& h : gHooks)
        {
            if (strcmp(nm, h.name) != 0) continue;
            void** slot = (void**)(m.base + r[i].r_offset);
            if (*slot == h.repl) continue;
            uintptr_t page = (uintptr_t)slot & ~(uintptr_t)(pg - 1);
            if (mprotect((void*)page, (size_t)pg, PROT_READ | PROT_WRITE) != 0) { LogF("mprotect failed for %s", nm); continue; }
            if (!*h.orig) *h.orig = *slot;
            *slot = h.repl;
            ++patched;
        }
    }
    return patched;
}

// SysV hash lookup of an exported symbol (libGameEngine.so has DT_HASH)
static void* FindExport(const Mod& m, const DynInfo& d, const char* name)
{
    if (!d.hash) return nullptr;
    const uint32_t* h = (const uint32_t*)d.hash;
    uint32_t nb = h[0], nc = h[1]; const uint32_t* bucket = h + 2; const uint32_t* chain = bucket + nb;
    uint32_t x = 0; for (const unsigned char* p = (const unsigned char*)name; *p; ++p) { x = (x << 4) + *p; uint32_t g = x & 0xf0000000u; if (g) x ^= g >> 24; x &= ~g; }
    const ElfW(Sym)* sym = (const ElfW(Sym)*)d.symtab; const char* str = (const char*)d.strtab;
    for (uint32_t i = bucket[x % nb]; i && i < nc; i = chain[i])
        if (sym[i].st_shndx != 0 && strcmp(str + sym[i].st_name, name) == 0) return (void*)(m.base + sym[i].st_value);
    return nullptr;
}

static bool gInstalled = false;
static bool TryInstall()
{
    if (gInstalled) return true;
    Mod m; dl_iterate_phdr(PhdrCb, &m);
    if (!m.found) return false;
    DynInfo d; if (!ParseDyn(m, d)) { LogF("cannot parse dynamic section of libGameEngine.so"); return false; }
    int n = PatchTable(m, d, d.jmprel, d.pltrelsz) + PatchTable(m, d, d.rel, d.relsz);
    gSmbFXAA = (unsigned char*)FindExport(m, d, "_ZN12RenderDevice17smbFXAntialiasingE");
    gFXOn    = (unsigned char*)FindExport(m, d, "_ZN20T3AfterEffectManager17mFXAfterEffectsOnE");
    gFXType  = (int*)FindExport(m, d, "_ZN12RenderDevice18smFXAntialiaseTypeE");
    LogF("hooks installed: %d slots patched; smbFXAntialiasing=%p mFXAfterEffectsOn=%p smFXAntialiaseType=%p", n, gSmbFXAA, gFXOn, gFXType);
    gInstalled = n > 0;
    return gInstalled;
}

static void* InstallThread(void*)
{
    for (int i = 0; i < 1200 && !gInstalled; ++i) { if (TryInstall()) break; usleep(50 * 1000); }   // up to 60 s
    if (!gInstalled) LogF("libGameEngine.so not found / nothing to hook - AURA AA inactive");
    return nullptr;
}

extern "C" __attribute__((visibility("default"))) jint JNI_OnLoad(JavaVM*, void*)
{
    ResolveDir();
    LoadCfg();
    LogF("---- AuraAA BUILD 4 loaded, ini='%s' dir='%s' enabled=%d preset=%d quality=%d strength=%.2f", gIniPath.c_str(), gDir.c_str(), gCfg.enabled, gCfg.preset, gCfg.quality, gCfg.strength);
    if (!gCfg.enabled) return JNI_VERSION_1_6;
    if (!TryInstall())
    {
        pthread_t t; pthread_attr_t a; pthread_attr_init(&a); pthread_attr_setdetachstate(&a, PTHREAD_CREATE_DETACHED);
        pthread_create(&t, &a, InstallThread, nullptr);
    }
    return JNI_VERSION_1_6;
}
