// RV Safehouse Money: lets the RV Safehouse Lua mod pay with your game cash (the wallet on your HUD).
//
// A Lua mod can't reach the game's wallet on its own, so this small plugin does it with ViceHook's own money calls
// (moneyGet / moneyAdd, see main.h) and talks to the mod over ViceHook's event bus (eventSubscribe / eventEmit):
//
//   from the mod   rvsafehouse.money.get                    -> reply: rvsafehouse.money.balance
//                  rvsafehouse.money.spend {"id":N,"amount":N}   take N dollars out of the wallet
//                  rvsafehouse.money.add   {"id":N,"amount":N}   pay N dollars into the wallet (a refund)
//   to the mod     rvsafehouse.money.balance {"v":1,"wallet":N}   once a second and after every payment (wallet -1: unreadable)
//                  rvsafehouse.money.result  {"v":1,"id":N,"ok":true|false,"wallet":N}
//
// It only ever touches the WALLET (VH_MONEY_WALLET), never the stash or the bank, and only in amounts of 1 to
// 999,999,999 dollars. It does nothing at all until the mod sends a request. ViceHook 0.14.0 or newer, game build 1.0.2.1.
#include "natives.h"  // includes main.h, types.h and nativecaller.h
#include "proto.h"

static HMODULE g_module;

static void emitBalance() {
    char buf[96];
    protoBalance(buf, sizeof(buf), (long long)moneyGet(VH_MONEY_WALLET));   // main.h: -1 when it can't be read
    eventEmit("rvsafehouse.money.balance", buf);
}

static void onGet(const char*, const char*, void*) { emitBalance(); }

// ---- Outfits: what the player wears, kept in 8 slots until the game closes (the game keeps an outfit by id; ViceHook has no way to write one to disk)
//   from the mod   rvsafehouse.outfit.get | .save {"slot":N} | .apply {"slot":N} | .release {"slot":N}      (N = 1..8)
//   to the mod     rvsafehouse.outfit.state {"v":1,"mask":M}   bit N-1 set = slot N holds an outfit
//                  rvsafehouse.outfit.result {"v":1,"op":"save|apply|release","slot":N,"ok":1|0}
static const int OUTFIT_SLOTS = 8;
static uint32_t g_outfit[OUTFIT_SLOTS + 1];
static volatile int g_applySlot = 0;      // an outfit waiting to be put on by the script loop (0 = none)

static void emitOutfitState() {
    int mask = 0;
    for (int i = 1; i <= OUTFIT_SLOTS; i++) if (g_outfit[i]) mask |= 1 << (i - 1);
    char buf[64];
    snprintf(buf, sizeof(buf), "{\"v\":1,\"mask\":%d}", mask);
    eventEmit("rvsafehouse.outfit.state", buf);
}
static void onOutfitGet(const char*, const char*, void*) { emitOutfitState(); }
static void onOutfit(const char* name, const char* json, void*) {
    long long slot = 0;
    const char* op = strstr(name, ".save") ? "save" : strstr(name, ".apply") ? "apply" : "release";
    int ok = 0;
    if (protoInt(json, "slot", &slot) && slot >= 1 && slot <= OUTFIT_SLOTS) {
        const Ped me = PLAYER::PLAYER_PED_ID();
        if (op[0] == 's') {
            const uint32_t id = outfitSave(me);                  // main.h: 0 when the game gave none
            if (id) { if (g_outfit[slot]) outfitRelease(g_outfit[slot]); g_outfit[slot] = id; ok = 1; }
        } else if (op[0] == 'a') {
            // outfitApply waits for the game, so ViceHook only lets the plugin's own script loop call it (not an event handler):
            // queue it, scriptMain applies it and sends the result
            if (g_outfit[slot]) { g_applySlot = (int)slot; return; }
        } else {
            if (g_outfit[slot]) { outfitRelease(g_outfit[slot]); g_outfit[slot] = 0; }
            ok = 1;
        }
    }
    char buf[96];
    snprintf(buf, sizeof(buf), "{\"v\":1,\"op\":\"%s\",\"slot\":%lld,\"ok\":%d}", op, slot, ok);
    eventEmit("rvsafehouse.outfit.result", buf);
    emitOutfitState();
}

// Handlers run on the script thread as this plugin's script, so moneyAdd is allowed here.
static void onPay(const char* name, const char* json, void*) {
    const bool spend = strcmp(name, "rvsafehouse.money.spend") == 0;
    long long id = 0, amount = 0;
    protoInt(json, "id", &id);
    BOOL ok = FALSE;
    if (protoInt(json, "amount", &amount) && protoAmountOk(amount))
        ok = moneyAdd(VH_MONEY_WALLET, spend ? -(int64_t)amount : (int64_t)amount);   // FALSE when the wallet has less
    char buf[128];
    protoResult(buf, sizeof(buf), id, ok ? 1 : 0, (long long)moneyGet(VH_MONEY_WALLET));
    eventEmit("rvsafehouse.money.result", buf);
    emitBalance();
}

static void scriptMain() {
    eventSubscribe(g_module, "rvsafehouse.money.get", onGet, nullptr);
    eventSubscribe(g_module, "rvsafehouse.money.spend", onPay, nullptr);
    eventSubscribe(g_module, "rvsafehouse.money.add", onPay, nullptr);
    eventSubscribe(g_module, "rvsafehouse.outfit.get", onOutfitGet, nullptr);
    eventSubscribe(g_module, "rvsafehouse.outfit.save", onOutfit, nullptr);
    eventSubscribe(g_module, "rvsafehouse.outfit.apply", onOutfit, nullptr);
    eventSubscribe(g_module, "rvsafehouse.outfit.release", onOutfit, nullptr);
    int tick = 0;
    for (;;) {
        if (g_applySlot) {                                      // a "wear this outfit" request: done here, as a script, because it waits for the game
            const int slot = g_applySlot;
            g_applySlot = 0;
            const BOOL ok = g_outfit[slot] && outfitApply(PLAYER::PLAYER_PED_ID(), g_outfit[slot]);
            char buf[96];
            snprintf(buf, sizeof(buf), "{\"v\":1,\"op\":\"apply\",\"slot\":%d,\"ok\":%d}", slot, ok ? 1 : 0);
            eventEmit("rvsafehouse.outfit.result", buf);
        }
        if (tick % 10 == 0) { emitBalance(); emitOutfitState(); }   // once a second; the mod treats a balance that stops arriving as "plugin not running"
        tick++;
        WAIT(100);
    }
}

BOOL APIENTRY DllMain(HMODULE module, DWORD reason, LPVOID) {
    if (reason == DLL_PROCESS_ATTACH) {
        g_module = module;
        scriptRegister(module, scriptMain);
    } else if (reason == DLL_PROCESS_DETACH) {
        scriptUnregister(module);   // its subscriptions go with it (the saved outfits stay with the game until it closes)
    }
    return TRUE;
}
