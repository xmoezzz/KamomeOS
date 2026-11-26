#include <QByteArray>
#include <QCoreApplication>
#include <QDateTime>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QStandardPaths>
#include <QString>
#include <QTimeZone>
#include <kshareddatacache.h>
#include <unicode/locid.h>
#include <unicode/tznames.h>
#include <unicode/uversion.h>
#include <pulse/pulseaudio.h>

#include <cerrno>
#include <cstdio>
#include <cstring>
#include <memory>
#include <string>
#include <unistd.h>

static void failure(const char *expression, int line)
{
    std::fprintf(stderr, "KAMOME_CACHE_PROBE_FAIL line=%d errno=%d: %s\n", line, errno, expression);
    std::fflush(stderr);
    _exit(1);
}
#define CHECK(value) do { if (!(value)) failure(#value, __LINE__); } while (0)

static int timezoneProbe()
{
    UVersionInfo version;
    char versionText[U_MAX_VERSION_STRING_LENGTH];
    u_getVersion(version);
    u_versionToString(version, versionText);
    std::printf("KAMOME_CACHE_PROBE_BEGIN mode=timezone Qt=%s ICU=%s\n", qVersion(), versionText);
    std::fflush(stdout);
    CHECK(version[0] == 76 && version[1] == 1);

    // Check the image's actual system-zone configuration. Never set TZ here:
    // an environment override would hide a missing /etc/localtime symlink.
    const bool tzIsSet = qEnvironmentVariableIsSet("TZ");
    CHECK(!tzIsSet);
    const QByteArray systemId = QTimeZone::systemTimeZoneId();
    const QTimeZone systemZone = QTimeZone::systemTimeZone();
    CHECK(systemId == "Etc/UTC" && systemZone.isValid() && systemZone.id() == systemId);
    const QDateTime current = QDateTime::currentDateTime();
    const QDateTime converted = current.toTimeZone(systemZone);
    const QDateTime epoch = QDateTime::fromSecsSinceEpoch(0, systemZone);
    const QDateTime localEpoch = QDateTime::fromSecsSinceEpoch(0);
    CHECK(current.isValid() && converted.isValid() && epoch.isValid() && localEpoch.isValid());
    CHECK(current.offsetFromUtc() == 0 && converted.offsetFromUtc() == 0
          && epoch.offsetFromUtc() == 0 && localEpoch.offsetFromUtc() == 0);
    CHECK(systemZone.offsetFromUtc(current) == 0 && systemZone.offsetFromUtc(epoch) == 0);
    CHECK(converted.toMSecsSinceEpoch() == current.toMSecsSinceEpoch());
    CHECK(epoch.toSecsSinceEpoch() == 0 && localEpoch.toSecsSinceEpoch() == 0);
    CHECK(epoch.date() == QDate(1970, 1, 1) && epoch.time() == QTime(0, 0)
          && localEpoch.date() == epoch.date() && localEpoch.time() == epoch.time());
    std::printf("KAMOME_QT_SYSTEM_TIMEZONE tz_env=%s id=%s zone_id=%s zone_valid=%d "
                "current_valid=%d current_offset=%d converted_valid=%d converted_offset=%d "
                "epoch_valid=%d epoch_offset=%d epoch_seconds=%lld "
                "local_epoch_valid=%d local_epoch_offset=%d local_epoch_seconds=%lld\n",
                tzIsSet ? "set" : "unset", systemId.constData(), systemZone.id().constData(),
                int(systemZone.isValid()), int(current.isValid()), current.offsetFromUtc(),
                int(converted.isValid()), converted.offsetFromUtc(), int(epoch.isValid()),
                epoch.offsetFromUtc(), static_cast<long long>(epoch.toSecsSinceEpoch()),
                int(localEpoch.isValid()), localEpoch.offsetFromUtc(),
                static_cast<long long>(localEpoch.toSecsSinceEpoch()));
    std::puts("PASS QT real default system timezone is Etc/UTC with valid current and epoch dates and zero UTC offsets");

    // Use the same upstream factory and location-name lookup as Plasma's
    // digital clock. A library without its real ICU resource data must fail
    // here explicitly, before any method is called on an invalid result.
    UErrorCode status = U_ZERO_ERROR;
    std::unique_ptr<icu::TimeZoneNames> names(
        icu::TimeZoneNames::createInstance(icu::Locale::getEnglish(), status));
    if (U_FAILURE(status) || !names) {
        std::fprintf(stderr, "KAMOME_ICU_TIMEZONE_ERROR status=%s object=%s\n",
                     u_errorName(status), names ? "present" : "null");
        failure("real ICU TimeZoneNames factory and resource data", __LINE__);
    }
    const auto zone = icu::UnicodeString::fromUTF8("Asia/Tokyo");
    icu::UnicodeString city;
    names->getExemplarLocationName(zone, city);
    CHECK(!city.isBogus() && city == icu::UnicodeString::fromUTF8("Tokyo"));
    icu::UnicodeString standard;
    names->getDisplayName(zone, UTZNM_LONG_STANDARD, 0, standard);
    CHECK(!standard.isBogus()
          && standard == icu::UnicodeString::fromUTF8("Japan Standard Time"));
    std::string cityText, standardText;
    city.toUTF8String(cityText);
    standard.toUTF8String(standardText);
    std::printf("KAMOME_ICU_TIMEZONE_NAMES locale=en zone=Asia/Tokyo city=%s standard=%s\n",
                cityText.c_str(), standardText.c_str());
    std::puts("PASS ICU real upstream timezone resource data provides Tokyo and Japan Standard Time in English");
    std::puts("KAMOME_CACHE_PROBE_EXIT mode=timezone status=0");
    return 0;
}

static void pulseDeferred(pa_mainloop_api *api, pa_defer_event *event, void *userdata)
{
    ++*static_cast<unsigned *>(userdata);
    api->defer_enable(event, 0);
}

static const char *pulseClient(size_t &tileBytes, unsigned &dispatched, pa_context_state_t &state)
{
    // RAII releases both actual objects before the caller reports any failure.
    std::unique_ptr<pa_mainloop, decltype(&pa_mainloop_free)> loop(pa_mainloop_new(), pa_mainloop_free);
    if (!loop) return "pa_mainloop_new returned null";
    pa_mainloop_api *api = pa_mainloop_get_api(loop.get());
    if (!api) return "pa_mainloop_get_api returned null";
    std::unique_ptr<pa_context, decltype(&pa_context_unref)> context(
        pa_context_new(api, "kamome-pulse-probe"), pa_context_unref);
    if (!context) return "pa_context_new returned null";
    state = pa_context_get_state(context.get());
    if (state != PA_CONTEXT_UNCONNECTED
        || pa_context_errno(context.get()) != PA_OK) return "new libpulse context is not unconnected and error-free";

    const pa_sample_spec sample{PA_SAMPLE_S16LE, 48000, 2};
    if (!pa_sample_spec_valid(&sample) || pa_frame_size(&sample) != 4) return "invalid actual libpulse sample format";
    tileBytes = pa_context_get_tile_size(context.get(), &sample);
    if (tileBytes < 4 || tileBytes >= 64U * 1024U || tileBytes % 4 != 0)
        return "actual libpulse memory pool has an invalid tile size";
    pa_defer_event *event = api->defer_new(api, pulseDeferred, &dispatched);
    if (!event) return "actual libpulse deferred event allocation failed";
    int status = 0;
    const int result = pa_mainloop_iterate(loop.get(), 0, &status);
    api->defer_free(event);
    if (result < 0 || dispatched != 1) return "actual libpulse mainloop did not dispatch exactly one event";
    state = pa_context_get_state(context.get());
    if (state != PA_CONTEXT_UNCONNECTED
        || pa_context_errno(context.get()) != PA_OK) return "libpulse context changed from its unconnected state";
    return nullptr;
}

static int pulseProbe()
{
    // Enable the upstream library's own diagnostics so the guest harness can
    // require its real 64 MiB shared-pool failure and private-pool fallback.
    // No connection API is called and no audio server is started.
    CHECK(qputenv("PULSE_LOG", "4"));
    const char *version = pa_get_library_version();
    std::printf("KAMOME_PULSE_VERSION actual=%s headers=%s\n",
                version ? version : "<null>", pa_get_headers_version());
    std::fflush(stdout);
    CHECK(version && std::strcmp(version, "17.0.0") == 0
          && std::strcmp(version, pa_get_headers_version()) == 0);
    std::printf("KAMOME_CACHE_PROBE_BEGIN mode=pulse Qt=%s PulseAudio=%s\n", qVersion(), version);
    std::fflush(stdout);
    size_t tileBytes = 0;
    unsigned dispatched = 0;
    pa_context_state_t state = PA_CONTEXT_FAILED;
    if (const char *problem = pulseClient(tileBytes, dispatched, state)) failure(problem, __LINE__);
    std::printf("KAMOME_PULSE_CLIENT state=%d tile_bytes=%zu dispatched=%u\n",
                static_cast<int>(state), tileBytes, dispatched);
    std::puts("PASS PULSE real upstream unconnected client survives private memory and unsupported priority inheritance fallbacks with dispatch and cleanup");
    std::puts("KAMOME_CACHE_PROBE_EXIT mode=pulse status=0");
    return 0;
}

int main(int argc, char **argv)
{
    CHECK(argc == 2);
    if (std::strcmp(argv[1], "--timezone") == 0 || std::strcmp(argv[1], "--pulse") == 0) {
        QCoreApplication application(argc, argv);
        CHECK(std::strcmp(qVersion(), "6.8.3") == 0);
        return std::strcmp(argv[1], "--pulse") == 0 ? pulseProbe() : timezoneProbe();
    }
    const bool anonymous = std::strcmp(argv[1], "--anonymous") == 0;
    CHECK(anonymous || std::strcmp(argv[1], "--file") == 0);
    const QByteArray directory = anonymous
        ? QByteArray("/proc/kamome-cache-probe")
        : QByteArray("/tmp/kamome-cache-probe-") + QByteArray::number(getpid());
    CHECK(qputenv("XDG_CACHE_HOME", directory));
    QCoreApplication application(argc, argv);
    application.setApplicationName(QStringLiteral("kamome-cache-probe"));
    CHECK(std::strcmp(qVersion(), "6.8.3") == 0);
    CHECK(QStandardPaths::writableLocation(QStandardPaths::GenericCacheLocation)
          == QString::fromUtf8(directory));
    if (anonymous) {
        // Use an actual unavailable procfs directory, without changing the
        // ordinary desktop environment or patching upstream cache behavior.
        CHECK(!QDir().mkpath(QString::fromUtf8(directory)));
        CHECK(!QFileInfo::exists(QString::fromUtf8(directory)));
    } else {
        CHECK(QDir().mkpath(QString::fromUtf8(directory)));
    }

    constexpr unsigned requested = 16U * 1024U * 1024U;
    constexpr qint64 mappedBytes = 16875624;
    const QString name = anonymous ? QStringLiteral("anonymous") : QStringLiteral("file");
    const QString path = QString::fromUtf8(directory) + QLatin1Char('/') + name + QStringLiteral(".kcache");
    const QString key = QStringLiteral("real-upstream-cache-value");
    const QString replyKey = QStringLiteral("second-mapping-value");
    QByteArray payload(1024 * 1024 + 37, '\0');
    for (qsizetype index = 0; index < payload.size(); ++index) {
        payload[index] = static_cast<char>((index * 29 + 17) & 255);
    }
    const QByteArray reply("independent KSharedDataCache mapping", 35);
    std::printf("KAMOME_CACHE_PROBE_BEGIN mode=%s Qt=%s payload=%u\n",
                anonymous ? "anonymous" : "file", qVersion(), requested);
    std::fflush(stdout);
    {
        KSharedDataCache first(name, requested);
        CHECK(first.totalSize() == requested);
        first.clear();
        CHECK(first.insert(key, payload));
        QByteArray actual;
        CHECK(first.find(key, &actual) && actual == payload);
        if (anonymous) {
            CHECK(!QFileInfo::exists(path));
            // A second fallback owns separate anonymous storage. It must not
            // accidentally attach to a file elsewhere in the normal cache dir.
            KSharedDataCache second(name, requested);
            CHECK(second.totalSize() == requested && !second.contains(key));
            CHECK(second.insert(replyKey, reply));
            CHECK(second.find(replyKey, &actual) && actual == reply);
            CHECK(!first.contains(replyKey));
            CHECK(first.find(key, &actual) && actual == payload);
        } else {
            CHECK(QFileInfo(path).isFile() && QFileInfo(path).size() == mappedBytes);
            {
                KSharedDataCache second(name, requested);
                CHECK(second.find(key, &actual) && actual == payload);
                CHECK(second.insert(replyKey, reply));
            }
            CHECK(first.find(replyKey, &actual) && actual == reply);
            CHECK(first.find(key, &actual) && actual == payload);
        }
    }
    if (anonymous) {
        CHECK(!QFileInfo::exists(path));
        std::puts("PASS CACHE real upstream anonymous fallback exceeds 16 MiB and retains independent insert/find data");
    } else {
        // Verify cache persistence after every earlier mapping has been closed.
        {
            KSharedDataCache reopened(name, requested);
            QByteArray actual;
            CHECK(reopened.find(key, &actual) && actual == payload);
            CHECK(reopened.find(replyKey, &actual) && actual == reply);
        }
        CHECK(QFile::remove(path));
        CHECK(QDir().rmdir(QString::fromUtf8(directory)));
        std::puts("PASS CACHE real upstream file-backed cache shares insert/find data and survives final mapping close");
    }
    std::printf("KAMOME_CACHE_PROBE_EXIT mode=%s status=0\n", anonymous ? "anonymous" : "file");
    return 0;
}
