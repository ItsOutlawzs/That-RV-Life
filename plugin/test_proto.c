#include "src/proto.h"
#include <assert.h>
int main(void) {
    long long v = 0;
    assert(protoInt("{\"id\":7,\"amount\":12000}", "amount", &v) && v == 12000);
    assert(protoInt("{ \"id\" : 7 , \"amount\" :  250 }", "amount", &v) && v == 250);
    assert(protoInt("{\"id\":7,\"amount\":12000}", "id", &v) && v == 7);
    assert(!protoInt("{\"id\":7}", "amount", &v));
    assert(!protoInt("{\"amount\":12.5}", "amount", &v));
    assert(!protoInt("{\"amount\":\"12\"}", "amount", &v));
    assert(!protoInt("{\"amount\":1e9}", "amount", &v));
    assert(!protoInt("{\"amount\":99999999999999}", "amount", &v));
    assert(protoInt("{\"amount\":-5}", "amount", &v) && v == -5);
    assert(!protoInt(NULL, "amount", &v));
    assert(!protoAmountOk(0) && !protoAmountOk(-5) && protoAmountOk(1) && protoAmountOk(999999999LL) && !protoAmountOk(1000000000LL));
    char b[128]; protoResult(b, sizeof b, 3, 1, 10932);
    assert(strcmp(b, "{\"v\":1,\"id\":3,\"ok\":true,\"wallet\":10932}") == 0);
    protoBalance(b, sizeof b, -1);
    assert(strcmp(b, "{\"v\":1,\"wallet\":-1}") == 0);
    puts("proto tests PASS");
    return 0;
}
