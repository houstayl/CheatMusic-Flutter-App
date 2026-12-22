# Keep JNA classes, fields (including Pointer.peer), and native methods required by Vosk
-dontwarn java.awt.**
-dontwarn javax.swing.**
-dontwarn com.sun.jna.**
-keep class com.sun.jna.** { *; }
-keepclassmembers class * extends com.sun.jna.** { *; }
-keep class * implements com.sun.jna.** { *; }

# Keep Vosk JNI/JNA bindings and PointerType subclasses
-dontwarn org.vosk.**
-keep class org.vosk.** { *; }
