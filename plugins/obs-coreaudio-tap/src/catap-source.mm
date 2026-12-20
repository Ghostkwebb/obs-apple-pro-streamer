#import <AppKit/AppKit.h>
#import <CoreAudio/CoreAudio.h>
#import <Foundation/Foundation.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <cerrno>
#include <csignal>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <dlfcn.h>
#include <libproc.h>
#include <map>
#include <poll.h>
#include <string>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <thread>
#include <unistd.h>
#include <vector>

#include <obs-module.h>
#include <util/platform.h>

#include "catap-protocol.h"

OBS_DECLARE_MODULE()
OBS_MODULE_AUTHOR("obs-apple-pro-streamer")
OBS_MODULE_USE_DEFAULT_LOCALE("obs-coreaudio-tap", "en-US")

static constexpr const char *kHelperBundleID = "io.github.obs-apple-pro-streamer.coreaudio-tap.helper";

enum CatapMode {
    CATAP_MODE_APP = 0,
    CATAP_MODE_SYSTEM_EXCLUDE = 1,
    CATAP_MODE_SYSTEM = 2,
};

struct CatapSource {
    obs_source_t *source{nullptr};

    int mode{CATAP_MODE_APP};
    std::string target;
    std::string custom_target;
    bool shutdown_inactive{false};
    bool show_all_processes{false};

    std::atomic<bool> stop_flag{true};
    std::atomic<int> listen_fd{-1};
    std::atomic<int> client_fd{-1};
    std::atomic<pid_t> helper_pid{0};
    std::string sock_path;
    std::thread reader_thread;
};

static std::atomic<uint64_t> g_sock_seq{0};

// CoreAudio Process Taps require NSAudioCaptureUsageDescription in the calling
// app's Info.plist. OBS.app omits it, so we launch an embedded helper bundle via
// NSWorkspace to obtain proper TCC attribution without modifying OBS.app.
static std::string get_helper_app_path() {
    Dl_info info = {};
    if (!dladdr(reinterpret_cast<const void *>(&obs_module_load), &info) || !info.dli_fname) {
        return {};
    }
    NSString *bin_path = [NSString stringWithUTF8String:info.dli_fname];
    NSString *contents_dir = [[bin_path stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
    NSString *helper_path = [[contents_dir stringByAppendingPathComponent:@"Helpers"]
        stringByAppendingPathComponent:@"CoreAudioTapHelper.app"];
    return std::string([helper_path UTF8String]);
}

static std::string get_effective_target(const CatapSource *ctx) {
    return ctx->custom_target.empty() ? ctx->target : ctx->custom_target;
}

static const char *mode_to_string(int mode) {
    switch (mode) {
    case CATAP_MODE_SYSTEM_EXCLUDE:
        return "system_exclude";
    case CATAP_MODE_SYSTEM:
        return "system";
    case CATAP_MODE_APP:
    default:
        return "app";
    }
}

static bool recv_all_poll(CatapSource *ctx, int fd, void *buf, size_t len) {
    uint8_t *p = static_cast<uint8_t *>(buf);
    size_t got = 0;
    while (got < len) {
        if (ctx->stop_flag.load(std::memory_order_acquire)) {
            return false;
        }
        struct pollfd pfd = {};
        pfd.fd = fd;
        pfd.events = POLLIN;
        int rc = poll(&pfd, 1, 200);
        if (rc < 0) {
            if (errno == EINTR) {
                continue;
            }
            return false;
        }
        if (rc == 0) {
            continue;
        }
        ssize_t n = recv(fd, p + got, len - got, 0);
        if (n > 0) {
            got += static_cast<size_t>(n);
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            return false;
        }
    }
    return true;
}

static void reader_loop(CatapSource *ctx) {
    int lfd = ctx->listen_fd.load(std::memory_order_acquire);
    int cfd = -1;

    while (!ctx->stop_flag.load(std::memory_order_acquire) && lfd >= 0) {
        struct pollfd pfd = {};
        pfd.fd = lfd;
        pfd.events = POLLIN;
        int rc = poll(&pfd, 1, 200);
        if (rc < 0) {
            if (errno == EINTR) {
                continue;
            }
            break;
        }
        if (rc == 0) {
            continue;
        }
        if (pfd.revents & POLLIN) {
            cfd = accept(lfd, nullptr, nullptr);
            if (cfd >= 0) {
                ctx->client_fd.store(cfd, std::memory_order_release);
                break;
            }
        }
    }

    if (cfd < 0) {
        return;
    }

    std::vector<float> pcm(CATAP_MAX_FRAMES * 2);
    while (!ctx->stop_flag.load(std::memory_order_acquire)) {
        catap_packet_header_t hdr = {};
        if (!recv_all_poll(ctx, cfd, &hdr, sizeof(hdr))) {
            break;
        }

        if (hdr.magic != CATAP_MAGIC || hdr.channels != 2 || hdr.frames == 0 || hdr.frames > CATAP_MAX_FRAMES ||
            hdr.sample_rate < 8000 || hdr.sample_rate > 384000) {
            blog(LOG_WARNING, "[obs-coreaudio-tap] invalid packet header (magic=0x%x ch=%u frames=%u sr=%u)", hdr.magic,
                 hdr.channels, hdr.frames, hdr.sample_rate);
            break;
        }

        size_t bytes = static_cast<size_t>(hdr.frames) * hdr.channels * sizeof(float);
        if (!recv_all_poll(ctx, cfd, pcm.data(), bytes)) {
            break;
        }

        struct obs_source_audio out = {};
        out.data[0] = reinterpret_cast<const uint8_t *>(pcm.data());
        out.frames = hdr.frames;
        out.speakers = SPEAKERS_STEREO;
        out.format = AUDIO_FORMAT_FLOAT;
        out.samples_per_sec = hdr.sample_rate;
        uint64_t dur_ns = static_cast<uint64_t>(hdr.frames) * 1000000000ULL / hdr.sample_rate;
        uint64_t now_ns = os_gettime_ns();
        out.timestamp = (now_ns > dur_ns) ? (now_ns - dur_ns) : now_ns;
        obs_source_output_audio(ctx->source, &out);
    }

    int old_cfd = ctx->client_fd.exchange(-1, std::memory_order_acq_rel);
    if (old_cfd >= 0) {
        close(old_cfd);
    }
}

static void stop_capture(CatapSource *ctx) {
    if (!ctx) {
        return;
    }

    ctx->stop_flag.store(true, std::memory_order_release);

    int cfd = ctx->client_fd.load(std::memory_order_acquire);
    if (cfd >= 0) {
        shutdown(cfd, SHUT_RDWR);
    }

    int lfd = ctx->listen_fd.exchange(-1, std::memory_order_acq_rel);
    if (lfd >= 0) {
        shutdown(lfd, SHUT_RDWR);
        close(lfd);
    }

    if (ctx->reader_thread.joinable()) {
        ctx->reader_thread.join();
    }

    cfd = ctx->client_fd.exchange(-1, std::memory_order_acq_rel);
    if (cfd >= 0) {
        close(cfd);
    }

    if (!ctx->sock_path.empty()) {
        unlink(ctx->sock_path.c_str());
        ctx->sock_path.clear();
    }

    pid_t pid = ctx->helper_pid.exchange(0, std::memory_order_acq_rel);
    if (pid > 0) {
        usleep(100000);
        if (kill(pid, 0) == 0) {
            kill(pid, SIGTERM);
        }
    }
}

static void start_capture(CatapSource *ctx) {
    stop_capture(ctx);

    if (ctx->shutdown_inactive && !obs_source_active(ctx->source)) {
        return;
    }

    std::string target = get_effective_target(ctx);
    if ((ctx->mode == CATAP_MODE_APP || ctx->mode == CATAP_MODE_SYSTEM_EXCLUDE) && target.empty()) {
        return;
    }

    std::string helper_app = get_helper_app_path();
    if (helper_app.empty()) {
        blog(LOG_ERROR, "[obs-coreaudio-tap] failed to resolve CoreAudioTapHelper.app path");
        return;
    }

    uint64_t seq = g_sock_seq.fetch_add(1, std::memory_order_relaxed);
    std::string sock_path = "/tmp/obs-catap-" + std::to_string(getpid()) + "-" + std::to_string(seq) + ".sock";
    unlink(sock_path.c_str());

    int lfd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (lfd < 0) {
        blog(LOG_ERROR, "[obs-coreaudio-tap] socket() failed: %s", strerror(errno));
        return;
    }

    struct sockaddr_un addr = {};
    addr.sun_family = AF_UNIX;
    if (sock_path.size() >= sizeof(addr.sun_path)) {
        close(lfd);
        return;
    }
    std::strncpy(addr.sun_path, sock_path.c_str(), sizeof(addr.sun_path) - 1);

    if (bind(lfd, reinterpret_cast<struct sockaddr *>(&addr), sizeof(addr)) != 0) {
        blog(LOG_ERROR, "[obs-coreaudio-tap] bind(%s) failed: %s", sock_path.c_str(), strerror(errno));
        close(lfd);
        return;
    }
    chmod(sock_path.c_str(), 0600);

    if (listen(lfd, 1) != 0) {
        blog(LOG_ERROR, "[obs-coreaudio-tap] listen() failed: %s", strerror(errno));
        close(lfd);
        unlink(sock_path.c_str());
        return;
    }

    ctx->sock_path = sock_path;
    ctx->listen_fd.store(lfd, std::memory_order_release);
    ctx->stop_flag.store(false, std::memory_order_release);
    ctx->reader_thread = std::thread(reader_loop, ctx);

    @autoreleasepool {
        NSURL *helper_url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:helper_app.c_str()]];
        NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
        cfg.createsNewApplicationInstance = YES;
        cfg.activates = NO;

        NSMutableArray<NSString *> *args = [NSMutableArray arrayWithArray:@[
            @"--socket", [NSString stringWithUTF8String:sock_path.c_str()],
            @"--mode", [NSString stringWithUTF8String:mode_to_string(ctx->mode)],
            @"--parent-pid", [NSString stringWithFormat:@"%d", getpid()],
        ]];
        if (!target.empty()) {
            [args addObject:@"--target"];
            [args addObject:[NSString stringWithUTF8String:target.c_str()]];
        }
        cfg.arguments = args;

        blog(LOG_INFO, "[obs-coreaudio-tap] launching helper mode=%s target='%s'", mode_to_string(ctx->mode),
             target.c_str());

        [[NSWorkspace sharedWorkspace]
            openApplicationAtURL:helper_url
                   configuration:cfg
               completionHandler:^(NSRunningApplication *app, NSError *error) {
                   if (error || !app) {
                       blog(LOG_ERROR, "[obs-coreaudio-tap] failed to launch helper: %s",
                            error ? [[error localizedDescription] UTF8String] : "unknown");
                       return;
                   }
                   if (ctx->stop_flag.load(std::memory_order_acquire)) {
                       [app terminate];
                       return;
                   }
                   ctx->helper_pid.store(app.processIdentifier, std::memory_order_release);
               }];
    }
}

static std::string normalize_bundle_id(const std::string &bid) {
    static const char *const suffixes[] = {
        ".helper.Renderer", ".helper.GPU", ".helper.Plugin", ".helper.renderer",
        ".helper.gpu",      ".helper.plugin", ".helper",      ".Helper",
    };
    std::string out = bid;
    for (const char *suf : suffixes) {
        std::string s(suf);
        if (out.size() > s.size() && out.compare(out.size() - s.size(), s.size(), s) == 0) {
            out.resize(out.size() - s.size());
            break;
        }
    }
    return out;
}

static std::string to_lower_str(std::string s) {
    std::transform(s.begin(), s.end(), s.begin(), [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
    return s;
}

static bool starts_with_ci(const std::string &s, const char *prefix) {
    std::string sl = to_lower_str(s);
    std::string pl = to_lower_str(prefix);
    return sl.size() >= pl.size() && sl.compare(0, pl.size(), pl) == 0;
}

static bool ends_with_ci(const std::string &s, const char *suffix) {
    std::string sl = to_lower_str(s);
    std::string ul = to_lower_str(suffix);
    return sl.size() >= ul.size() && sl.compare(sl.size() - ul.size(), ul.size(), ul) == 0;
}

static bool is_excluded_bundle(const std::string &bid, bool show_all) {
    if (bid == kHelperBundleID) {
        return true;
    }
    if (show_all) {
        return false;
    }
    return starts_with_ci(bid, "com.obsproject.obs-studio") || bid == "com.apple.finder" ||
           starts_with_ci(bid, "com.apple.");
}

static void populate_target_list(obs_property_t *list, const std::string &saved_target, bool show_all) {
    obs_property_list_clear(list);

    std::map<std::string, std::string> entries;

    @autoreleasepool {
        for (NSRunningApplication *app in [NSWorkspace sharedWorkspace].runningApplications) {
            if (!app.bundleIdentifier || app.bundleIdentifier.length == 0) {
                continue;
            }
            std::string key = normalize_bundle_id([app.bundleIdentifier UTF8String]);
            if (key.empty() || is_excluded_bundle(key, show_all)) {
                continue;
            }
            if (!show_all && app.activationPolicy != NSApplicationActivationPolicyRegular) {
                continue;
            }
            if (entries.find(key) == entries.end()) {
                std::string name = app.localizedName ? [app.localizedName UTF8String] : key;
                entries[key] = show_all ? (name + " (" + key + ")") : name;
            }
        }

        AudioObjectPropertyAddress addr = {
            kAudioHardwarePropertyProcessObjectList,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain,
        };
        UInt32 data_size = 0;
        if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, nullptr, &data_size) == noErr &&
            data_size > 0) {
            std::vector<AudioObjectID> objs(data_size / sizeof(AudioObjectID));
            if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, nullptr, &data_size, objs.data()) ==
                noErr) {
                objs.resize(data_size / sizeof(AudioObjectID));
                for (AudioObjectID oid : objs) {
                    AudioObjectPropertyAddress pid_addr = {
                        kAudioProcessPropertyPID,
                        kAudioObjectPropertyScopeGlobal,
                        kAudioObjectPropertyElementMain,
                    };
                    pid_t pid = 0;
                    UInt32 psize = sizeof(pid);
                    if (AudioObjectGetPropertyData(oid, &pid_addr, 0, nullptr, &psize, &pid) != noErr || pid <= 0) {
                        continue;
                    }

                    AudioObjectPropertyAddress bid_addr = {
                        kAudioProcessPropertyBundleID,
                        kAudioObjectPropertyScopeGlobal,
                        kAudioObjectPropertyElementMain,
                    };
                    CFStringRef cf_bid = nullptr;
                    UInt32 bsize = sizeof(cf_bid);
                    std::string raw_bid;
                    std::string bid;
                    if (AudioObjectGetPropertyData(oid, &bid_addr, 0, nullptr, &bsize, &cf_bid) == noErr && cf_bid) {
                        NSString *ns_bid = (__bridge_transfer NSString *)cf_bid;
                        raw_bid = [ns_bid UTF8String];
                        bid = normalize_bundle_id(raw_bid);
                    }

                    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];

                    if (!bid.empty()) {
                        if (is_excluded_bundle(bid, show_all)) {
                            continue;
                        }
                        if (!show_all) {
                            if (!app || app.activationPolicy != NSApplicationActivationPolicyAccessory) {
                                continue;
                            }
                            if (ends_with_ci(raw_bid, "Helper") || ends_with_ci(bid, "Helper")) {
                                continue;
                            }
                        }
                        if (entries.find(bid) == entries.end()) {
                            std::string name = (app && app.localizedName) ? [app.localizedName UTF8String] : bid;
                            entries[bid] = show_all ? (name + " (" + bid + ")") : name;
                        }
                    } else {
                        char pathbuf[PROC_PIDPATHINFO_MAXSIZE] = {};
                        int len = proc_pidpath(pid, pathbuf, sizeof(pathbuf));
                        if (len > 0) {
                            std::string path(pathbuf, static_cast<size_t>(len));
                            if (!show_all && (starts_with_ci(path, "/System/") || starts_with_ci(path, "/usr/"))) {
                                continue;
                            }
                            size_t pos = path.find_last_of("/\\");
                            std::string base = (pos == std::string::npos) ? path : path.substr(pos + 1);
                            if (!base.empty() && entries.find(base) == entries.end()) {
                                entries[base] =
                                    show_all ? (base + obs_module_text("ProcessSuffix")) : base;
                            }
                        }
                    }
                }
            }
        }
    }

    std::map<std::string, int> label_counts;
    for (const auto &kv : entries) {
        label_counts[to_lower_str(kv.second)]++;
    }

    std::vector<std::pair<std::string, std::string>> sorted;
    sorted.reserve(entries.size());
    for (const auto &kv : entries) {
        std::string label = kv.second;
        if (!show_all && label_counts[to_lower_str(label)] > 1) {
            label += " (" + kv.first + ")";
        }
        sorted.emplace_back(std::move(label), kv.first);
    }

    std::sort(sorted.begin(), sorted.end(), [](const auto &a, const auto &b) {
        std::string la = to_lower_str(a.first);
        std::string lb = to_lower_str(b.first);
        return (la != lb) ? (la < lb) : (a.second < b.second);
    });

    for (const auto &item : sorted) {
        obs_property_list_add_string(list, item.first.c_str(), item.second.c_str());
    }

    if (!saved_target.empty() && entries.find(saved_target) == entries.end()) {
        std::string missing_label = saved_target + obs_module_text("NotRunningSuffix");
        obs_property_list_add_string(list, missing_label.c_str(), saved_target.c_str());
    }
}

static bool refresh_clicked(obs_properties_t *props, obs_property_t *, void *data) {
    auto *ctx = static_cast<CatapSource *>(data);
    obs_property_t *target_list = obs_properties_get(props, "target");
    if (target_list) {
        populate_target_list(target_list, ctx ? ctx->target : "", ctx ? ctx->show_all_processes : false);
    }
    return true;
}

static bool show_all_changed(void *data, obs_properties_t *props, obs_property_t *, obs_data_t *settings) {
    auto *ctx = static_cast<CatapSource *>(data);
    bool show_all = obs_data_get_bool(settings, "show_all_processes");
    std::string saved = obs_data_get_string(settings, "target");
    if (ctx) {
        ctx->show_all_processes = show_all;
        if (saved.empty()) {
            saved = ctx->target;
        }
    }
    obs_property_t *target_list = obs_properties_get(props, "target");
    if (target_list) {
        populate_target_list(target_list, saved, show_all);
    }
    return true;
}

static bool mode_changed(obs_properties_t *props, obs_property_t *, obs_data_t *settings) {
    int mode = static_cast<int>(obs_data_get_int(settings, "mode"));
    bool show_target = (mode != CATAP_MODE_SYSTEM);
    const char *const target_props[] = {"target", "refresh", "custom_target", "show_all_processes"};
    for (const char *name : target_props) {
        obs_property_t *p = obs_properties_get(props, name);
        if (p) {
            obs_property_set_visible(p, show_target);
        }
    }
    return true;
}

static const char *catap_get_name(void *) {
    return obs_module_text("SourceName");
}

static void catap_get_defaults(obs_data_t *settings) {
    obs_data_set_default_int(settings, "mode", CATAP_MODE_APP);
    obs_data_set_default_string(settings, "target", "");
    obs_data_set_default_string(settings, "custom_target", "");
    obs_data_set_default_bool(settings, "shutdown_inactive", false);
    obs_data_set_default_bool(settings, "show_all_processes", false);
}

static obs_properties_t *catap_get_properties(void *data) {
    auto *ctx = static_cast<CatapSource *>(data);
    obs_properties_t *props = obs_properties_create();

    obs_property_t *mode_list =
        obs_properties_add_list(props, "mode", obs_module_text("Mode"), OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_INT);
    obs_property_list_add_int(mode_list, obs_module_text("Mode.App"), CATAP_MODE_APP);
    obs_property_list_add_int(mode_list, obs_module_text("Mode.SystemExclude"), CATAP_MODE_SYSTEM_EXCLUDE);
    obs_property_list_add_int(mode_list, obs_module_text("Mode.SystemAll"), CATAP_MODE_SYSTEM);
    obs_property_set_modified_callback(mode_list, mode_changed);

    obs_property_t *target_list = obs_properties_add_list(
        props, "target", obs_module_text("TargetApp"), OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_STRING);
    populate_target_list(target_list, ctx ? ctx->target : "", ctx ? ctx->show_all_processes : false);

    obs_properties_add_button2(props, "refresh", obs_module_text("RefreshApps"), refresh_clicked, ctx);
    obs_property_t *show_all_prop =
        obs_properties_add_bool(props, "show_all_processes", obs_module_text("ShowAllProcesses"));
    obs_property_set_modified_callback2(show_all_prop, show_all_changed, ctx);
    obs_properties_add_text(props, "custom_target", obs_module_text("CustomTarget"), OBS_TEXT_DEFAULT);
    obs_properties_add_bool(props, "shutdown_inactive", obs_module_text("ShutdownInactive"));

    bool show_target = (!ctx || ctx->mode != CATAP_MODE_SYSTEM);
    const char *const target_props[] = {"target", "refresh", "custom_target", "show_all_processes"};
    for (const char *name : target_props) {
        obs_property_t *p = obs_properties_get(props, name);
        if (p) {
            obs_property_set_visible(p, show_target);
        }
    }

    return props;
}

static void catap_update(void *data, obs_data_t *settings) {
    auto *ctx = static_cast<CatapSource *>(data);
    int new_mode = static_cast<int>(obs_data_get_int(settings, "mode"));
    std::string new_target = obs_data_get_string(settings, "target");
    std::string new_custom = obs_data_get_string(settings, "custom_target");
    bool new_shutdown = obs_data_get_bool(settings, "shutdown_inactive");
    bool new_show_all = obs_data_get_bool(settings, "show_all_processes");

    bool changed = (new_mode != ctx->mode) || (new_target != ctx->target) || (new_custom != ctx->custom_target) ||
                   (new_shutdown != ctx->shutdown_inactive);

    ctx->mode = new_mode;
    ctx->target = new_target;
    ctx->custom_target = new_custom;
    ctx->shutdown_inactive = new_shutdown;
    ctx->show_all_processes = new_show_all;

    if (changed ||
        (ctx->stop_flag.load(std::memory_order_acquire) && (!ctx->shutdown_inactive || obs_source_active(ctx->source)))) {
        start_capture(ctx);
    }
}

static void catap_activate(void *data) {
    auto *ctx = static_cast<CatapSource *>(data);
    if (ctx->shutdown_inactive) {
        start_capture(ctx);
    }
}

static void catap_deactivate(void *data) {
    auto *ctx = static_cast<CatapSource *>(data);
    if (ctx->shutdown_inactive) {
        stop_capture(ctx);
    }
}

static void *catap_create(obs_data_t *settings, obs_source_t *source) {
    auto *ctx = new CatapSource();
    ctx->source = source;
    ctx->mode = static_cast<int>(obs_data_get_int(settings, "mode"));
    ctx->target = obs_data_get_string(settings, "target");
    ctx->custom_target = obs_data_get_string(settings, "custom_target");
    ctx->shutdown_inactive = obs_data_get_bool(settings, "shutdown_inactive");
    ctx->show_all_processes = obs_data_get_bool(settings, "show_all_processes");

    start_capture(ctx);
    return ctx;
}

static void catap_destroy(void *data) {
    auto *ctx = static_cast<CatapSource *>(data);
    stop_capture(ctx);
    delete ctx;
}

static struct obs_source_info g_catap_source_info = {};

bool obs_module_load(void) {
    std::signal(SIGPIPE, SIG_IGN);

    g_catap_source_info.id = "coreaudio_process_tap";
    g_catap_source_info.type = OBS_SOURCE_TYPE_INPUT;
    g_catap_source_info.output_flags = OBS_SOURCE_AUDIO;
    g_catap_source_info.get_name = catap_get_name;
    g_catap_source_info.create = catap_create;
    g_catap_source_info.destroy = catap_destroy;
    g_catap_source_info.get_defaults = catap_get_defaults;
    g_catap_source_info.get_properties = catap_get_properties;
    g_catap_source_info.update = catap_update;
    g_catap_source_info.activate = catap_activate;
    g_catap_source_info.deactivate = catap_deactivate;

    obs_register_source(&g_catap_source_info);
    blog(LOG_INFO, "[obs-coreaudio-tap] loaded");
    return true;
}

void obs_module_unload(void) {
    blog(LOG_INFO, "[obs-coreaudio-tap] unloaded");
}
