ARCHS := arm64 arm64e
TARGET := iphone:clang:16.5:15.0
INSTALL_TARGET_PROCESSES := Preferences

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = BigTimePrefs

BigTimePrefs_FILES = BigTimePrefsRootListController.m
BigTimePrefs_FRAMEWORKS = UIKit Foundation CoreGraphics
BigTimePrefs_PRIVATE_FRAMEWORKS = Preferences
BigTimePrefs_INSTALL_PATH = /Library/PreferenceBundles
BigTimePrefs_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
BigTimePrefs_LDFLAGS = -undefined dynamic_lookup

include $(THEOS_MAKE_PATH)/bundle.mk
