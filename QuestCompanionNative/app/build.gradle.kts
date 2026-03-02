plugins {
    id("com.android.application")
}

android {
    namespace = "com.unitydriver.quest.companion"
    compileSdk = 34

    defaultConfig {
        applicationId = "com.unitydriver.quest.companion"
        minSdk = 29       // Quest 2 minimum
        targetSdk = 32    // Quest target
        versionCode = 1
        versionName = "1.0.0"

        externalNativeBuild {
            cmake {
                arguments(
                    "-DANDROID_STL=c++_shared",
                    "-DANDROID_PLATFORM=android-29"
                )
                abiFilters("arm64-v8a") // Quest is arm64 only
            }
        }

        ndk {
            abiFilters += "arm64-v8a"
        }
    }

    externalNativeBuild {
        cmake {
            path = file("src/main/cpp/CMakeLists.txt")
            version = "3.22.1"
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = false
        }
    }

    packaging {
        jniLibs {
            useLegacyPackaging = true
        }
    }
}
