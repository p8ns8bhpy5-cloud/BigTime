include ../BigTime_Build.mk
include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = BigTimePrefs
BigTimePrefs_FILES = $(wildcard *.m)
BigTimePrefs_CFLAGS = -fobjc-arc -I. \
                      -Wno-unused-function -Wno-unused-variable -Wno-unused-but-set-variable \
                      -Wno-unused-parameter -Wno-unused-value
BigTimePrefs_FRAMEWORKS = UIKit Foundation UniformTypeIdentifiers
BigTimePrefs_PRIVATE_FRAMEWORKS = Preferences
BigTimePrefs_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/bundle.mk
