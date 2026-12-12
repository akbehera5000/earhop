package com.earhop.logger

import android.content.Context
import java.io.File
import java.io.IOException
import java.net.URL
import java.security.MessageDigest
import javax.net.ssl.HttpsURLConnection
import org.json.JSONArray
import org.json.JSONObject

/** Local, opt-in management of the standalone Vector module. EarHop never loads its code. */
internal object AirPodsCompatibility {
    private const val CLI = "/data/adb/lspd/cli"
    private const val MODULE = "me.kavishdevar.librepods"
    private const val BLUETOOTH = "com.android.bluetooth"
    const val RELEASE_URL = "https://github.com/librepods-org/librepods/releases/tag/v1.0.4"
    private const val APK_URL = "https://github.com/librepods-org/librepods/releases/download/v1.0.4/LibrePods-FOSS-v1.0.4-100040301-release.apk"
    private const val APK_SIZE = 13_608_565L
    private const val APK_SHA256 = "813e2e532b45cb6184a87908b9036e0984661f834a396cf7619d443f9b74db54"

    enum class Status { VECTOR_MISSING, NOT_INSTALLED, OFF, ON, OTHER_SCOPE, UNSUPPORTED, MODULE_CONFLICT }

    private val activeModule get() = if (BuildConfig.TABLET_BUILD) "com.earhop.logger" else MODULE

    fun status(): Status {
        if (BuildConfig.TABLET_BUILD && (android.os.Build.MODEL != "SM-T970" || android.os.Build.VERSION.SDK_INT != 33)) {
            return Status.UNSUPPORTED
        }
        if (!RootShell.run("[ -x $CLI ]").first) return Status.VECTOR_MISSING
        val modules = data(command("$CLI modules --json ls"))
        val ownerModules = (0 until modules.length()).map(modules::getJSONObject)
            .filter { it.optInt("UID", -1) in 0..99999 }
        if (BuildConfig.TABLET_BUILD && ownerModules.any {
                it.optString("PACKAGE") == MODULE && it.optString("STATUS") == "enabled"
            } && scope(MODULE).contains(BLUETOOTH to 0)) return Status.MODULE_CONFLICT
        if (!hasPackage(activeModule)) return Status.NOT_INSTALLED
        val module = ownerModules.firstOrNull { it.optString("PACKAGE") == activeModule }
        val scope = scope(activeModule)
        if (scope.isNotEmpty() && !bluetoothOnly(scope)) return Status.OTHER_SCOPE
        return if (module?.optString("STATUS") == "enabled") {
            if (bluetoothOnly(scope)) Status.ON else Status.OTHER_SCOPE
        } else Status.OFF
    }

    private fun scope(module: String): List<Pair<String, Int>> {
        val scopeRows = data(command("$CLI scope --json ls $module"))
        return (0 until scopeRows.length()).map { index ->
            scopeRows.getJSONObject(index).let { it.optString("APP_PACKAGE") to it.optInt("USER_ID", -1) }
        }
    }

    internal fun bluetoothOnly(scope: List<Pair<String, Int>>): Boolean =
        scope.singleOrNull() == (BLUETOOTH to 0)

    private fun hasPackage(name: String): Boolean =
        RootShell.run("pm path --user 0 $name | grep -q '^package:'").first

    @Synchronized
    fun setEnabled(ctx: Context, enabled: Boolean): Status {
        check(ctx.getSystemService(android.os.UserManager::class.java)?.isSystemUser == true) {
            "Manage compatibility from the tablet’s owner profile."
        }
        val before = status()
        if (before !in setOf(Status.OFF, Status.ON, Status.NOT_INSTALLED) || (before == Status.ON) == enabled) return before
        if (enabled) {
            check(hasPackage(BLUETOOTH)) { "This device uses an unsupported Bluetooth service." }
            if (!BuildConfig.TABLET_BUILD && before == Status.NOT_INSTALLED) {
                val apk = File.createTempFile("airpods-compat-", ".apk", ctx.cacheDir)
                try {
                    download(apk)
                    val path = "'" + apk.absolutePath.replace("'", "'\\''") + "'"
                    // With -S, omitting the path reads stdin and avoids Samsung's rejection of a bare "-".
                    command("pm install --user 0 --pkg $MODULE -S ${apk.length()} < $path", 45)
                    check(hasPackage(MODULE)) { "Android did not confirm the LibrePods install. Use the manual steps below." }
                } finally {
                    apk.delete()
                }
            }
            command("$CLI scope set $activeModule $BLUETOOTH/0")
            command("$CLI modules enable $activeModule")
        } else {
            command("$CLI modules disable $activeModule")
        }
        val after = status()
        check(after == if (enabled) Status.ON else Status.OFF) { "Vector did not confirm the change." }
        return after
    }

    @Synchronized
    fun restartBluetooth() {
        val bluetooth = bluetoothPid() ?: throw IOException("Turn Bluetooth on in Android Settings, then try again.")
        command("kill -TERM $bluetooth")
        repeat(25) {
            Thread.sleep(200)
            bluetoothPid()?.let { if (it != bluetooth) return }
        }
        throw IOException("Bluetooth did not come back yet. Try turning it off and on in Android Settings.")
    }

    private fun bluetoothPid(): Int? = RootShell.run("pidof $BLUETOOTH").second
        .trim().toIntOrNull()?.takeIf { it > 1 }

    private fun command(cmd: String, timeout: Long = 15): String {
        val (ok, output) = RootShell.run(cmd, timeout)
        if (!ok) {
            EhLog.w("airpods compatibility: local operation failed (${output.take(180)})")
            throw IOException("Automatic setup couldn’t finish. Use the manual steps below.")
        }
        return output
    }

    private fun data(output: String): JSONArray = JSONObject(output).run {
        if (optBoolean("success")) getJSONArray("data")
        else throw IOException("Vector couldn't read its module list or scope.")
    }

    private fun download(apk: File) {
        val connection = URL(APK_URL).openConnection() as HttpsURLConnection
        connection.connectTimeout = 12_000
        connection.readTimeout = 15_000
        val digest = MessageDigest.getInstance("SHA-256")
        try {
            connection.inputStream.use { input ->
                apk.outputStream().use { output ->
                    val buffer = ByteArray(32 * 1024)
                    var received = 0L
                    val deadline = android.os.SystemClock.elapsedRealtime() + 90_000
                    while (true) {
                        val n = input.read(buffer)
                        if (n < 0) break
                        received += n
                        if (received > APK_SIZE || android.os.SystemClock.elapsedRealtime() > deadline) {
                            throw IOException("The compatibility download did not match the expected release.")
                        }
                        digest.update(buffer, 0, n)
                        output.write(buffer, 0, n)
                    }
                }
            }
        } catch (e: IOException) {
            throw IOException("Couldn’t download the compatibility module. Check your connection and try again.", e)
        } finally {
            connection.disconnect()
        }
        val hash = digest.digest().joinToString("") { "%02x".format(it) }
        if (apk.length() != APK_SIZE || hash != APK_SHA256) {
            throw IOException("The compatibility download could not be verified.")
        }
    }
}
