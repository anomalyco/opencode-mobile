# Works around a native crash in JIT-compiled OkHttp hostname parsing by keeping the IDN table out of that method.
-keep,allowobfuscation class okhttp3.internal.idn.** { <fields>; <methods>; }

-keepclasseswithmembernames,includedescriptorclasses class ai.opencode.server.p2p.BloodP2pNative {
    native <methods>;
}
