#include <android/log.h>
#include <elf.h>
#include <link.h>

#include <array>
#include <atomic>
#include <cstdint>
#include <cstring>
#include <string_view>

namespace {
constexpr char TAG[] = "EarHopTabRadio";
constexpr char BLUETOOTH_LIBRARY[] = "/apex/com.android.btservices/lib64/libbluetooth_jni.so";
// SM-T970 T970XXS7DXH1, verified against this APEX's ELF and GAP_ConnOpen disassembly.
constexpr std::array<uint8_t, 16> BUILD_ID{
    0xe1, 0x50, 0x78, 0xe4, 0x5d, 0x31, 0x1e, 0x16, 0x2d, 0x34, 0xc7, 0x70, 0x65, 0x0f, 0xa0, 0xce};
constexpr uintptr_t GAP_CONNECT = 0x5d79e8;
constexpr size_t CONFIG_SIZE = 0x48;
constexpr size_t FCR_PRESENT = 0x24;
constexpr size_t FCR_MODE = 0x26;
constexpr uint8_t BASIC = 0;
constexpr uint8_t ERTM = 3;
constexpr uint8_t CLASSIC = 1;
constexpr uint16_t AIRPODS_CONTROL = 0x1001;
constexpr std::array<uint8_t, 3> AIRPODS_OUI{0x28, 0x2d, 0x7f};

using GapConnect = uint16_t (*)(const char*, uint8_t, bool, const uint8_t*, uint16_t, uint16_t,
                               uint8_t*, uint8_t*, uint16_t, void*, uint8_t);
using Hook = int (*)(void*, void*, void**);
using Loaded = void (*)(const char*, void*);
struct NativeApi {
    uint32_t version;
    Hook hook;
    int (*unhook)(void*);
};

GapConnect original = nullptr;
Hook hook = nullptr;
std::atomic_bool attempted{false};

uint16_t connectAirPods(const char* name, uint8_t service, bool server, const uint8_t* address,
                        uint16_t psm, uint16_t mps, uint8_t* config, uint8_t* mode,
                        uint16_t security, void* callback, uint8_t transport) {
    if (server || psm != AIRPODS_CONTROL || transport != CLASSIC || !address || !config ||
        std::memcmp(address, AIRPODS_OUI.data(), AIRPODS_OUI.size()) != 0 ||
        config[FCR_PRESENT] != 1 || config[FCR_MODE] != ERTM || (mode && *mode != ERTM)) {
        return original(name, service, server, address, psm, mps, config, mode, security, callback, transport);
    }

    // Offer Basic mode through the normal negotiation. Keep the original Bluetooth authentication and encryption flags.
    alignas(uint64_t) std::array<uint8_t, CONFIG_SIZE> basicConfig;
    std::memcpy(basicConfig.data(), config, basicConfig.size());
    basicConfig[FCR_PRESENT] = 0;
    basicConfig[FCR_MODE] = BASIC;
    uint8_t basicMode = BASIC;
    __android_log_write(ANDROID_LOG_INFO, TAG, "Using Classic Basic mode for the AirPods control socket");
    return original(name, service, server, address, psm, mps, basicConfig.data(), &basicMode,
                    security, callback, transport);
}

bool hasExpectedBuild(const dl_phdr_info& image) {
    for (size_t i = 0; i < image.dlpi_phnum; ++i) {
        const auto& section = image.dlpi_phdr[i];
        if (section.p_type != PT_NOTE) continue;
        const auto* data = reinterpret_cast<const uint8_t*>(image.dlpi_addr + section.p_vaddr);
        size_t left = section.p_filesz;
        while (left >= sizeof(Elf64_Nhdr)) {
            Elf64_Nhdr header;
            std::memcpy(&header, data, sizeof(header));
            data += sizeof(header);
            left -= sizeof(header);
            const size_t name = (static_cast<size_t>(header.n_namesz) + 3) & ~size_t{3};
            const size_t desc = (static_cast<size_t>(header.n_descsz) + 3) & ~size_t{3};
            if (name > left || desc > left - name) break;
            if (header.n_type == NT_GNU_BUILD_ID && header.n_namesz == 4 &&
                header.n_descsz == BUILD_ID.size() && std::memcmp(data, "GNU", 4) == 0) {
                return std::memcmp(data + name, BUILD_ID.data(), BUILD_ID.size()) == 0;
            }
            data += name + desc;
            left -= name + desc;
        }
    }
    return false;
}

int install(dl_phdr_info* image, size_t, void*) {
    if (!image->dlpi_name || std::string_view(image->dlpi_name) != BLUETOOTH_LIBRARY) return 0;
    if (!hook || attempted.exchange(true)) return 1;
    if (!hasExpectedBuild(*image)) {
        __android_log_write(ANDROID_LOG_WARN, TAG, "Unsupported Bluetooth build. No radio changes applied.");
        return 1;
    }
    auto* entry = reinterpret_cast<void*>(image->dlpi_addr + GAP_CONNECT);
    if (hook(entry, reinterpret_cast<void*>(connectAirPods), reinterpret_cast<void**>(&original)) == 0 && original) {
        __android_log_write(ANDROID_LOG_INFO, TAG, "AirPods-only Bluetooth compatibility ready");
    } else {
        __android_log_write(ANDROID_LOG_WARN, TAG, "Vector could not install the AirPods compatibility hook");
    }
    return 1;
}

void onLibraryLoaded(const char* name, void*) {
    if (name && std::string_view(name).find("libbluetooth_jni.so") != std::string_view::npos) {
        dl_iterate_phdr(install, nullptr);
    }
}
}

extern "C" [[gnu::visibility("default"), gnu::used]] Loaded native_init(const NativeApi* api) {
    if (!api || !api->hook) return nullptr;
    hook = api->hook;
    dl_iterate_phdr(install, nullptr);
    return onLibraryLoaded;
}
