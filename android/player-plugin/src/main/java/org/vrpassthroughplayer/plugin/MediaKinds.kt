package org.vrpassthroughplayer.plugin

/** Only videos and STRM shortcuts are selectable media. Covers are fetched separately. */
internal object MediaKinds {
    fun supported(name: String) = StrmFile.named(name) || DlnaClient.isVideoName(name)

    fun listedFileName(name: String) =
        name.substringAfterLast('.', "").lowercase() in DlnaClient.VIDEO_EXTENSIONS ||
            StrmFile.named(name)

    fun renameableFileName(name: String) = listedFileName(name)

    fun fileNameKind(name: String) =
        if (SidecarSubtitles.supportedFile(name)) "subtitle" else "video"

    fun hiddenFolder(name: String) = name.startsWith(".")

    fun macCompanions(names: Collection<String>): Set<String> {
        val listed = names.toHashSet()
        return names.filterTo(HashSet()) { it.startsWith("._") && it.substring(2) in listed }
    }
}
