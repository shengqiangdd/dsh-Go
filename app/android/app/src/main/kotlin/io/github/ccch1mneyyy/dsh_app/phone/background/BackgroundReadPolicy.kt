package io.github.ccch1mneyyy.dsh_app.phone.background

/** Chooses the cheapest read that can still satisfy an optional visual request. */
internal object BackgroundReadPolicy {
    fun probeTreeFirst(image: Boolean, automaticImage: Boolean, knownPoor: Boolean, ocrOnly: Boolean): Boolean =
        !image && !knownPoor && (ocrOnly || automaticImage)
}
