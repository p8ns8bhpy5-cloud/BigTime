include ../BigTime_Build.mk
include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = BigTimePrefs
BigTimePrefs_FILES = $(wildcard *.m)
BigTimePrefs_CFLAGS = -fobjc-arc -I. -Wno-deprecated-declarations -Wno-unused-function
BigTimePrefs_FRAMEWORKS = UIKit Foundation UniformTypeIdentifiers
BigTimePrefs_PRIVATE_FRAMEWORKS = Preferences
BigTimePrefs_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/bundle.mk
