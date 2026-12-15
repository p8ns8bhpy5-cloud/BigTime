DEBUG = 0
FINALPACKAGE = 1

ARCHS = arm64 arm64e

include BigTime_Build.mk
include $(THEOS)/makefiles/common.mk

TWEAK_NAME = BigTime
BigTime_FILES = $(wildcard Sources/*.m)
BigTime_CFLAGS = -fobjc-arc -I./Sources -I./Headers -Wno-deprecated-declarations -Wno-unused-function
BigTime_FRAMEWORKS = UIKit Foundation CoreFoundation CoreText QuartzCore CoreGraphics
# NathanLR + ElleKit 进程内只有 libellekit，没有独立 CydiaSubstrate.framework，
# 也不保证导出 MSHookMessageEx。全部 hook 用纯 runtime method_setImplementation
# （手写 IMP 替换，不使用 Logos %hook，也不链接 substrate）。
BigTime_LDFLAGS = -undefined dynamic_lookup

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += BigTimePrefs
include $(THEOS_MAKE_PATH)/aggregate.mk
