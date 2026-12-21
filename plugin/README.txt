RVSafehouseMoney.asi - lets RV Safehouse pay with your game cash.

INSTALL: put RVSafehouseMoney.asi in the mods folder next to ViceMenu.asi, restart the game (or press Insert to reload plugins).
RV Safehouse notices it by itself. Without it, RV Safehouse uses its own budget.

WHAT IT DOES: reads and changes ONLY the wallet (the cash on your HUD) with ViceHook's moneyGet / moneyAdd. It never touches the
stash or the bank. It does nothing until RV Safehouse asks. It needs ViceHook 0.14.0 or newer and game build 1.0.2.1.
Messages (ViceHook event bus): see the comment at the top of src/plugin.cpp.

BUILD: copy the SDK folder of a ViceHook release zip next to CMakeLists.txt, then
    cmake -B build -A x64 && cmake --build build --config Release
The unit test for the message parser is test_proto.c (gcc test_proto.c -o t && ./t).
