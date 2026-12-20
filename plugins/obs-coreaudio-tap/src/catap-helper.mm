#import <AppKit/AppKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/AudioHardware.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <Foundation/Foundation.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <cerrno>
#include <chrono>
#include <csignal>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <libproc.h>
#include <string>
#include <sys/socket.h>
#include <sys/un.h>
#include <thread>
#include <unistd.h>
#include <vector>

#include "catap-protocol.h"

static constexpr uint32_t kRingFrames = 65536u; // Power of two for mask wrap
static constexpr uint32_t kRingMask = kRingFrames - 1u;

// Lock-free single-producer / single-consumer ring buffer so the CoreAudio
// IOProc never allocates, locks, or performs socket I/O.
struct AudioRingBuffer {
    float data[kRingFrames * 2];
    std::atomic<uint32_t> write_pos{0};
    std::atomic<uint32_t> read_pos{0};

    inline void push_frame(float left, float right) noexcept {
        uint32_t w = write_pos.load(std::memory_order_relaxed);
        uint32_t r = read_pos.load(std::memory_order_acquire);
        if (w - r >= kRingFrames) {
            return;
        }
        uint32_t idx = (w & kRingMask) * 2u;
        data[idx] = left;
        data[idx + 1u] = right;
        write_pos.store(w + 1u, std::memory_order_release);
    }

    uint32_t pop(float *out, uint32_t max_frames) noexcept {
        uint32_t r = read_pos.load(std::memory_order_relaxed);
        uint32_t w = write_pos.load(std::memory_order_acquire);
        uint32_t avail = w - r;
        if (avail == 0) {
            return 0;
        }
        uint32_t n = (avail < max_frames) ? avail : max_frames;
        for (uint32_t i = 0; i < n; ++i) {
            uint32_t idx = ((r + i) & kRingMask) * 2u;
            out[i * 2u] = data[idx];
            out[i * 2u + 1u] = data[idx + 1u];
        }
        read_pos.store(r + n, std::memory_order_release);
        return n;
    }

    void reset() noexcept {
        read_pos.store(0, std::memory_order_relaxed);
        write_pos.store(0, std::memory_order_relaxed);
    }
};

struct HelperState {
    AudioRingBuffer ring;
    std::atomic<bool> should_exit{false};
    std::atomic<bool> process_list_dirty{false};
    std::atomic<uint32_t> sample_rate{48000};

    int sock_fd{-1};
    pid_t parent_pid{0};
    std::string mode{"app"};
    std::string target;

    AudioObjectID tap_id{kAudioObjectUnknown};
    AudioObjectID agg_id{kAudioObjectUnknown};
    AudioDeviceIOProcID io_proc_id{nullptr};
    std::vector<AudioObjectID> active_ids;
};

static HelperState g_state;

static void handle_signal(int) {
    g_state.should_exit.store(true, std::memory_order_release);
}

static bool send_all(int fd, const void *buf, size_t len) {
    const uint8_t *p = static_cast<const uint8_t *>(buf);
    size_t sent = 0;
    while (sent < len) {
        if (g_state.should_exit.load(std::memory_order_acquire)) {
            return false;
        }
        ssize_t n = send(fd, p + sent, len - sent, 0);
        if (n > 0) {
            sent += static_cast<size_t>(n);
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            return false;
        }
    }
    return true;
}

static std::vector<AudioObjectID> get_process_object_list() {
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyProcessObjectList,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain,
    };
    UInt32 data_size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, nullptr, &data_size) != noErr ||
        data_size == 0) {
        return {};
    }

    std::vector<AudioObjectID> list(data_size / sizeof(AudioObjectID));
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, nullptr, &data_size, list.data()) != noErr) {
        return {};
    }
    list.resize(data_size / sizeof(AudioObjectID));
    return list;
}

static pid_t get_process_pid(AudioObjectID obj_id) {
    AudioObjectPropertyAddress addr = {
        kAudioProcessPropertyPID,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain,
    };
    pid_t pid = 0;
    UInt32 size = sizeof(pid);
    if (AudioObjectGetPropertyData(obj_id, &addr, 0, nullptr, &size, &pid) != noErr) {
        return 0;
    }
    return pid;
}

static NSString *get_process_bundle_id(AudioObjectID obj_id) {
    AudioObjectPropertyAddress addr = {
        kAudioProcessPropertyBundleID,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain,
    };
    CFStringRef cf_bid = nullptr;
    UInt32 size = sizeof(cf_bid);
    if (AudioObjectGetPropertyData(obj_id, &addr, 0, nullptr, &size, &cf_bid) != noErr || !cf_bid) {
        return @"";
    }
    NSString *ns_bid = (__bridge_transfer NSString *)cf_bid;
    return ns_bid ? ns_bid : @"";
}

static std::string get_exe_path(pid_t pid) {
    if (pid <= 0) {
        return {};
    }
    char buf[PROC_PIDPATHINFO_MAXSIZE] = {};
    int len = proc_pidpath(pid, buf, sizeof(buf));
    if (len <= 0) {
        return {};
    }
    return std::string(buf, static_cast<size_t>(len));
}

static std::string get_basename(const std::string &path) {
    size_t pos = path.find_last_of("/\\");
    return (pos == std::string::npos) ? path : path.substr(pos + 1);
}

static std::string to_lower(std::string s) {
    std::transform(s.begin(), s.end(), s.begin(), [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
    return s;
}

static bool matches_target(pid_t pid,
                           NSString *bundle_id,
                           const std::string &exe_path,
                           const std::string &target_lower) {
    if (target_lower.empty()) {
        return false;
    }

    // Match exact bundle ID or dotted helper children (e.g. com.hnc.Discord.helper.*).
    std::string bid = to_lower(bundle_id ? [bundle_id UTF8String] : "");
    if (!bid.empty()) {
        if (bid == target_lower) {
            return true;
        }
        if (bid.size() > target_lower.size() && bid.compare(0, target_lower.size(), target_lower) == 0 &&
            bid[target_lower.size()] == '.') {
            return true;
        }
    }

    if (!exe_path.empty()) {
        if (to_lower(get_basename(exe_path)).find(target_lower) != std::string::npos ||
            to_lower(exe_path).find(target_lower) != std::string::npos) {
            return true;
        }
    }

    if (pid > 0) {
        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        if (app && app.localizedName && to_lower([app.localizedName UTF8String]) == target_lower) {
            return true;
        }
    }

    return false;
}

static void list_apps() {
    for (AudioObjectID obj_id : get_process_object_list()) {
        pid_t pid = get_process_pid(obj_id);
        NSString *bid = get_process_bundle_id(obj_id);
        std::string exe = get_basename(get_exe_path(pid));
        std::printf("%u %d %s %s\n", obj_id, static_cast<int>(pid), bid.length ? [bid UTF8String] : "-",
                    exe.empty() ? "-" : exe.c_str());
    }
}

static std::vector<AudioObjectID> compute_target_ids(const std::string &mode,
                                                     const std::string &target,
                                                     pid_t parent_pid) {
    std::string target_lower = to_lower(target);
    pid_t self_pid = getpid();
    std::vector<AudioObjectID> result;

    for (AudioObjectID obj_id : get_process_object_list()) {
        pid_t pid = get_process_pid(obj_id);
        if (mode == "app") {
            if (pid == self_pid || (parent_pid > 0 && pid == parent_pid)) {
                continue;
            }
            if (matches_target(pid, get_process_bundle_id(obj_id), get_exe_path(pid), target_lower)) {
                result.push_back(obj_id);
            }
        } else if (mode == "system_exclude") {
            if (pid == self_pid || (parent_pid > 0 && pid == parent_pid) ||
                matches_target(pid, get_process_bundle_id(obj_id), get_exe_path(pid), target_lower)) {
                result.push_back(obj_id);
            }
        } else {
            if (pid == self_pid || (parent_pid > 0 && pid == parent_pid)) {
                result.push_back(obj_id);
            }
        }
    }

    std::sort(result.begin(), result.end());
    result.erase(std::unique(result.begin(), result.end()), result.end());
    return result;
}

static OSStatus tap_io_proc(AudioObjectID,
                            const AudioTimeStamp *,
                            const AudioBufferList *in_input_data,
                            const AudioTimeStamp *,
                            AudioBufferList *,
                            const AudioTimeStamp *,
                            void *client_data) {
    auto *state = static_cast<HelperState *>(client_data);
    if (!in_input_data || in_input_data->mNumberBuffers == 0) {
        return noErr;
    }

    const AudioBuffer &b0 = in_input_data->mBuffers[0];
    if (!b0.mData || b0.mDataByteSize == 0) {
        return noErr;
    }

    if (in_input_data->mNumberBuffers >= 2 && in_input_data->mBuffers[1].mData && b0.mNumberChannels == 1) {
        const float *left = static_cast<const float *>(b0.mData);
        const float *right = static_cast<const float *>(in_input_data->mBuffers[1].mData);
        uint32_t frames = std::min<uint32_t>(b0.mDataByteSize / sizeof(float),
                                             in_input_data->mBuffers[1].mDataByteSize / sizeof(float));
        for (uint32_t i = 0; i < frames; ++i) {
            state->ring.push_frame(left[i], right[i]);
        }
    } else if (b0.mNumberChannels >= 2) {
        const float *samples = static_cast<const float *>(b0.mData);
        uint32_t ch = b0.mNumberChannels;
        uint32_t frames = b0.mDataByteSize / (sizeof(float) * ch);
        for (uint32_t i = 0; i < frames; ++i) {
            state->ring.push_frame(samples[i * ch], samples[i * ch + 1u]);
        }
    } else if (b0.mNumberChannels == 1) {
        const float *samples = static_cast<const float *>(b0.mData);
        uint32_t frames = b0.mDataByteSize / sizeof(float);
        for (uint32_t i = 0; i < frames; ++i) {
            state->ring.push_frame(samples[i], samples[i]);
        }
    }

    return noErr;
}

static void teardown_tap() {
    if (g_state.agg_id != kAudioObjectUnknown) {
        if (g_state.io_proc_id) {
            AudioDeviceStop(g_state.agg_id, g_state.io_proc_id);
            AudioDeviceDestroyIOProcID(g_state.agg_id, g_state.io_proc_id);
            g_state.io_proc_id = nullptr;
        }
        AudioHardwareDestroyAggregateDevice(g_state.agg_id);
        g_state.agg_id = kAudioObjectUnknown;
    }
    if (g_state.tap_id != kAudioObjectUnknown) {
        AudioHardwareDestroyProcessTap(g_state.tap_id);
        g_state.tap_id = kAudioObjectUnknown;
    }
    g_state.ring.reset();
}

static bool setup_tap(const std::vector<AudioObjectID> &ids) {
    teardown_tap();

    if (g_state.mode == "app" && ids.empty()) {
        g_state.active_ids.clear();
        return true;
    }

    if (@available(macOS 14.2, *)) {
        NSMutableArray<NSNumber *> *ns_ids = [NSMutableArray arrayWithCapacity:ids.size()];
        for (AudioObjectID oid : ids) {
            [ns_ids addObject:@(oid)];
        }

        CATapDescription *desc = (g_state.mode == "app")
                                     ? [[CATapDescription alloc] initStereoMixdownOfProcesses:ns_ids]
                                     : [[CATapDescription alloc] initStereoGlobalTapButExcludeProcesses:ns_ids];
        desc.name = @"OBS CoreAudio Tap";
        desc.privateTap = YES;
        desc.muteBehavior = CATapUnmuted;

        AudioObjectID tap_id = kAudioObjectUnknown;
        OSStatus err = AudioHardwareCreateProcessTap(desc, &tap_id);
        if (err != noErr || tap_id == kAudioObjectUnknown) {
            std::fprintf(stderr, "[CoreAudioTapHelper] AudioHardwareCreateProcessTap failed: %d\n",
                         static_cast<int>(err));
            return false;
        }
        g_state.tap_id = tap_id;

        AudioObjectPropertyAddress uid_addr = {
            kAudioTapPropertyUID,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain,
        };
        CFStringRef cf_uid = nullptr;
        UInt32 uid_size = sizeof(cf_uid);
        err = AudioObjectGetPropertyData(tap_id, &uid_addr, 0, nullptr, &uid_size, &cf_uid);
        if (err != noErr || !cf_uid) {
            teardown_tap();
            return false;
        }
        NSString *tap_uid = (__bridge_transfer NSString *)cf_uid;

        AudioObjectPropertyAddress fmt_addr = {
            kAudioTapPropertyFormat,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain,
        };
        AudioStreamBasicDescription tap_asbd = {};
        UInt32 fmt_size = sizeof(tap_asbd);
        if (AudioObjectGetPropertyData(tap_id, &fmt_addr, 0, nullptr, &fmt_size, &tap_asbd) == noErr &&
            tap_asbd.mSampleRate >= 8000.0) {
            g_state.sample_rate.store(static_cast<uint32_t>(tap_asbd.mSampleRate + 0.5), std::memory_order_release);
        } else {
            g_state.sample_rate.store(48000u, std::memory_order_release);
        }

        NSDictionary *agg_dict = @{
            @kAudioAggregateDeviceNameKey: @"OBS-CoreAudio-Tap",
            @kAudioAggregateDeviceUIDKey: [[NSUUID UUID] UUIDString],
            @kAudioAggregateDeviceIsPrivateKey: @YES,
            @kAudioAggregateDeviceIsStackedKey: @NO,
            @kAudioAggregateDeviceTapAutoStartKey: @YES,
            @kAudioAggregateDeviceTapListKey: @[
                @{
                    @kAudioSubTapUIDKey: tap_uid,
                    @kAudioSubTapDriftCompensationKey: @YES,
                }
            ],
        };

        AudioObjectID agg_id = kAudioObjectUnknown;
        err = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)agg_dict, &agg_id);
        if (err != noErr || agg_id == kAudioObjectUnknown) {
            std::fprintf(stderr, "[CoreAudioTapHelper] AudioHardwareCreateAggregateDevice failed: %d\n",
                         static_cast<int>(err));
            teardown_tap();
            return false;
        }
        g_state.agg_id = agg_id;

        AudioObjectPropertyAddress dev_fmt_addr = {
            kAudioDevicePropertyStreamFormat,
            kAudioObjectPropertyScopeInput,
            kAudioObjectPropertyElementMain,
        };
        AudioStreamBasicDescription dev_asbd = {};
        UInt32 dev_fmt_size = sizeof(dev_asbd);
        if (AudioObjectGetPropertyData(agg_id, &dev_fmt_addr, 0, nullptr, &dev_fmt_size, &dev_asbd) == noErr &&
            dev_asbd.mSampleRate >= 8000.0) {
            g_state.sample_rate.store(static_cast<uint32_t>(dev_asbd.mSampleRate + 0.5), std::memory_order_release);
        }

        AudioDeviceIOProcID proc_id = nullptr;
        err = AudioDeviceCreateIOProcID(agg_id, tap_io_proc, &g_state, &proc_id);
        if (err != noErr || !proc_id) {
            teardown_tap();
            return false;
        }
        g_state.io_proc_id = proc_id;

        err = AudioDeviceStart(agg_id, proc_id);
        if (err != noErr) {
            teardown_tap();
            return false;
        }

        g_state.active_ids = ids;
        return true;
    }

    return false;
}

static int connect_unix_socket(const std::string &path) {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        return -1;
    }

    struct sockaddr_un addr = {};
    addr.sun_family = AF_UNIX;
    if (path.size() >= sizeof(addr.sun_path)) {
        close(fd);
        return -1;
    }
    std::strncpy(addr.sun_path, path.c_str(), sizeof(addr.sun_path) - 1);

    for (int attempt = 0; attempt < 25; ++attempt) {
        if (g_state.should_exit.load(std::memory_order_acquire)) {
            close(fd);
            return -1;
        }
        if (connect(fd, reinterpret_cast<struct sockaddr *>(&addr), sizeof(addr)) == 0) {
            int sndbuf = 262144;
            setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sndbuf, sizeof(sndbuf));
            return fd;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(100));
    }

    close(fd);
    return -1;
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        std::signal(SIGPIPE, SIG_IGN);
        std::signal(SIGTERM, handle_signal);
        std::signal(SIGINT, handle_signal);

        std::string sock_path;
        bool do_list = false;

        for (int i = 1; i < argc; ++i) {
            std::string arg = argv[i];
            if (arg == "--list-apps") {
                do_list = true;
            } else if (arg == "--socket" && i + 1 < argc) {
                sock_path = argv[++i];
            } else if (arg == "--mode" && i + 1 < argc) {
                g_state.mode = argv[++i];
            } else if (arg == "--target" && i + 1 < argc) {
                g_state.target = argv[++i];
            } else if (arg == "--parent-pid" && i + 1 < argc) {
                g_state.parent_pid = static_cast<pid_t>(std::atoi(argv[++i]));
            }
        }

        if (do_list) {
            list_apps();
            return 0;
        }

        if (sock_path.empty()) {
            std::fprintf(stderr,
                         "Usage: CoreAudioTapHelper --socket <path> --mode <app|system_exclude|system> [--target <str>] "
                         "[--parent-pid <pid>]\n");
            return 1;
        }

        g_state.sock_fd = connect_unix_socket(sock_path);
        if (g_state.sock_fd < 0) {
            return 1;
        }

        AudioObjectPropertyAddress proc_addr = {
            kAudioHardwarePropertyProcessObjectList,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain,
        };
        AudioObjectPropertyListenerBlock listener_block = ^(UInt32, const AudioObjectPropertyAddress *) {
            g_state.process_list_dirty.store(true, std::memory_order_release);
        };
        dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
        AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &proc_addr, q, listener_block);

        setup_tap(compute_target_ids(g_state.mode, g_state.target, g_state.parent_pid));

        std::thread sender_thread([]() {
            std::vector<float> pcm(1024 * 2);
            while (!g_state.should_exit.load(std::memory_order_acquire)) {
                uint32_t frames = g_state.ring.pop(pcm.data(), 1024);
                if (frames == 0) {
                    std::this_thread::sleep_for(std::chrono::milliseconds(2));
                    continue;
                }
                catap_packet_header_t hdr = {};
                hdr.magic = CATAP_MAGIC;
                hdr.frames = frames;
                hdr.channels = 2;
                hdr.sample_rate = g_state.sample_rate.load(std::memory_order_acquire);

                if (!send_all(g_state.sock_fd, &hdr, sizeof(hdr)) ||
                    !send_all(g_state.sock_fd, pcm.data(), static_cast<size_t>(frames) * 2u * sizeof(float))) {
                    g_state.should_exit.store(true, std::memory_order_release);
                    break;
                }
            }
        });

        auto last_check = std::chrono::steady_clock::now();
        while (!g_state.should_exit.load(std::memory_order_acquire)) {
            auto now = std::chrono::steady_clock::now();
            bool periodic = (now - last_check) >= std::chrono::seconds(2);
            if (periodic) {
                last_check = now;
                if (g_state.parent_pid > 0 && kill(g_state.parent_pid, 0) != 0) {
                    g_state.should_exit.store(true, std::memory_order_release);
                    break;
                }
            }

            if (g_state.process_list_dirty.exchange(false, std::memory_order_acq_rel) || periodic) {
                auto ids = compute_target_ids(g_state.mode, g_state.target, g_state.parent_pid);
                if (ids != g_state.active_ids) {
                    setup_tap(ids);
                }
            }

            std::this_thread::sleep_for(std::chrono::milliseconds(100));
        }

        if (sender_thread.joinable()) {
            sender_thread.join();
        }

        AudioObjectRemovePropertyListenerBlock(kAudioObjectSystemObject, &proc_addr, q, listener_block);
        teardown_tap();

        if (g_state.sock_fd >= 0) {
            close(g_state.sock_fd);
            g_state.sock_fd = -1;
        }
    }
    return 0;
}
