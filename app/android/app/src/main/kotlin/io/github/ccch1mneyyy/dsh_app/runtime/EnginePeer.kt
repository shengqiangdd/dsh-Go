package io.github.ccch1mneyyy.dsh_app.runtime

/**
 * Whether a local socket peer is this app's engine. Root mode starts PRoot through `su`, so
 * the guest's phone relay and SIWC store connections present kernel uid 0 instead of the
 * app's uid. A uid-0 process already controls the device; both bridges still require their
 * per-launch token or HMAC challenge.
 */
internal fun isEnginePeer(uid: Int, appUid: Int): Boolean = uid == appUid || uid == 0
