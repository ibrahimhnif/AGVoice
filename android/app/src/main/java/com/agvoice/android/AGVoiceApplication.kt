package com.agvoice.android

import android.app.Application
import com.agvoice.android.core.GeminiLiveClient
import com.agvoice.android.data.AppSettings
import com.agvoice.android.dictation.DictationController

class AGVoiceApplication : Application() {
    lateinit var settings: AppSettings
        private set

    lateinit var geminiClient: GeminiLiveClient
        private set

    lateinit var dictationController: DictationController
        private set

    override fun onCreate() {
        super.onCreate()
        instance = this
        settings = AppSettings(this)
        geminiClient = GeminiLiveClient()
        dictationController = DictationController(
            context = this,
            settings = settings,
            geminiClient = geminiClient
        )
    }

    companion object {
        @Volatile
        lateinit var instance: AGVoiceApplication
            private set
    }
}
