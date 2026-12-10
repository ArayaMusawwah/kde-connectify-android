package org.kde.superconnectify

object NativeMedia {
    init {
        System.loadLibrary("linksy_bridge")
    }

    external fun broadcastMediaState(stateJson: String): Boolean
}
