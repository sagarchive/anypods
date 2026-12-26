package dev.anypods.core

import dev.anypods.core.realme.RealmeDriver
import dev.anypods.core.sony.SonyDriver

/** Every protocol the Android app speaks. */
val DriverRegistry.Companion.standard: DriverRegistry by lazy { DriverRegistry(listOf(RealmeDriver.registration, SonyDriver.registration)) }
