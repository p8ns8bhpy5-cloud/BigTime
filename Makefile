DEBUG = 0
FINALPACKAGE = 1

ARCHS = arm64 arm64e

include BigTime_Build.mk
include $(THEOS)/makefiles/common.mk

TWEAK_NAME = BigTime
BigTime_FILES = $(wildcard Hooks/*.xm Sources/*.m)
BigTime_CFLAGS = -fobjc-arc -I./Sources -Wno-deprecated-declarations -Wno-unused-function
BigTime_FRAMEWORKS = UIKit Foundation CoreFoundation CoreText QuartzCore CoreGraphics
# 与 LockTime 一致：Logos internal generator 生成纯 runtime method_setImplementation，
# 不链接 CydiaSubstrate，不依赖 MSHookMessageEx，NathanLR+ElleKit 进程内可直接运行。
BigTime_LOGOS_DEFAULT_GENERATOR = internal
BigTime_LDFLAGS = -undefined dynamic_lookup

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += BigTimePrefs
include $(THEOS_MAKE_PATH)/aggregate.mk
