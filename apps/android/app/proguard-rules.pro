# Remo has no reflection of its own: records are read and written with org.json
# and SQLite directly. The libraries (Compose, Play services, WorkManager) ship
# their own consumer rules.

# Keep readable stack traces in crash reports.
-keepattributes SourceFile,LineNumberTable
-renamesourcefileattribute SourceFile

# WorkManager opens its Room database by reflection. Since Android Gradle Plugin
# 9, keeping a class no longer keeps its constructor, and the rule that ships
# with Room 2.6 only names the class: without this the release app crashes on
# launch. Can go once WorkManager brings a Room version that keeps it.
-keep class * extends androidx.room.RoomDatabase { <init>(); }
