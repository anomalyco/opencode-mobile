package ai.opencode.feature.settings.whatsnew.entries

import ai.opencode.core.strings.localized
import ai.opencode.feature.settings.R
import ai.opencode.feature.settings.whatsnew.WhatsNewEntry
import ai.opencode.feature.settings.whatsnew.WhatsNewEntry.Companion.smaller
import ai.opencode.feature.settings.whatsnew.WhatsNewShipped

internal val WhatsNewShipped.noConnectingCaption: WhatsNewEntry
    get() = smaller(
        id = "no-connecting-caption",
        day = "2026-11-26",
        title = localized(R.string.settings_whatsnew_entry_no_connecting_caption_title),
        symbol = "waveform",
        summary = localized(R.string.settings_whatsnew_entry_no_connecting_caption_summary),
    )
