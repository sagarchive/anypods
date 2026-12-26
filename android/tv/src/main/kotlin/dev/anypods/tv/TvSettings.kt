package dev.anypods.tv

import android.content.Context
import android.view.Gravity

enum class CardPlace(val title: String, val gravity: Int) {
    topRight("Top right", Gravity.TOP or Gravity.END), top("Top centre", Gravity.TOP or Gravity.CENTER_HORIZONTAL),
    topLeft("Top left", Gravity.TOP or Gravity.START), bottomRight("Bottom right", Gravity.BOTTOM or Gravity.END),
}

class TvSettings(context: Context) {
    private val store = context.getSharedPreferences("settings", Context.MODE_PRIVATE)
    /** On these TVs Google shows its own pairing card, so ours starts switched off. */
    private val googlePairs = context.packageManager.hasSystemFeature("com.google.android.feature.FAST_PAIRING")

    var cards: Boolean by flag("cards", true)
    var pairingCard: Boolean by flag("pairingCard", !googlePairs)
    var changeCards: Boolean by flag("changeCards", true)
    var lowBattery: Boolean by flag("lowBattery", true)
    var autoPause: Boolean by flag("autoPause", false)
    var place: CardPlace
        get() = CardPlace.entries.firstOrNull { it.name == store.getString("place", null) } ?: CardPlace.topRight
        set(value) = store.edit().putString("place", value.name).apply()

    private fun flag(key: String, default: Boolean) = object : kotlin.properties.ReadWriteProperty<TvSettings, Boolean> {
        override fun getValue(thisRef: TvSettings, property: kotlin.reflect.KProperty<*>) = thisRef.store.getBoolean(key, default)
        override fun setValue(thisRef: TvSettings, property: kotlin.reflect.KProperty<*>, value: Boolean) = thisRef.store.edit().putBoolean(key, value).apply()
    }
}
