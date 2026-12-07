LOCAL_PATH := $(call my-dir)
include $(CLEAR_VARS)
LOCAL_MODULE    := AuraAA
LOCAL_SRC_FILES := aura_hook.cpp
LOCAL_CPPFLAGS  := -std=c++14 -O2 -fno-exceptions -fno-rtti
LOCAL_LDLIBS    := -lGLESv2 -lEGL -llog -ldl
include $(BUILD_SHARED_LIBRARY)
