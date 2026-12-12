package com.earhop.logger.vector;

import android.os.Build;
import android.util.Log;
import io.github.libxposed.api.XposedModule;
import io.github.libxposed.api.XposedModuleInterface.PackageLoadedParam;

public final class TabRadioModule extends XposedModule {
    @Override
    public void onPackageLoaded(PackageLoadedParam param) {
        if (!"com.android.bluetooth".equals(param.getPackageName()) ||
                !"SM-T970".equals(Build.MODEL) || Build.VERSION.SDK_INT != 33) return;
        try {
            String apk = getModuleApplicationInfo().sourceDir;
            System.load(apk + "!/lib/arm64-v8a/libearhop_tab_radio.so");
        } catch (LinkageError | RuntimeException error) {
            log(Log.WARN, "EarHopTabRadio", "Could not load tablet Bluetooth compatibility", error);
        }
    }
}
