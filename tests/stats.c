#include "../FrameStats.h"
#include <assert.h>
#include <stdio.h>

static void near(double x, double y) { assert(fabs(x - y) < 0.001); }

int main(void) {
    SFHistoryBuffer h = {0};
    assert(!sfMeasure(&h, 10, true).ready);
    sfRecord(&h, 0);
    sfRecord(&h, NAN);
    sfRecord(&h, INFINITY);
    assert(h.count == 0);
    for (int hz = 30; hz <= 120; hz *= 2) {
        h = (SFHistoryBuffer){0};
        for (int i = 0; i <= 30 * hz; ++i) sfRecord(&h, 1 + (double)i / hz);
        sfRecord(&h, 31);
        sfRecord(&h, 30);
        sfRecord(&h, 0);
        SFStats r = sfMeasure(&h, 31, true);
        assert(r.ready && r.lowReady);
        near(r.fps, hz);
        near(r.milliseconds, 1000.0 / hz);
        near(r.low, hz);
        assert(!sfMeasure(&h, 31, false).lowReady);
        assert(sfMeasure(&h, 31.5, false).fps < hz * .7);
        near(sfMeasure(&h, 32, true).fps, 0);
        sfRecord(&h, 33.0);
        assert(h.count == 1 && !sfMeasure(&h, 33, true).ready);
    }
    h = (SFHistoryBuffer){0};
    for (int j = 0; j < 100; ++j) sfRecord(&h, 5 + j * .01);
    assert(!sfMeasure(&h, 5.99, true).lowReady);
    sfRecord(&h, 6.04);
    near(sfMeasure(&h, 6.04, true).low, 20);
    SFStream streams[SFStreamCount] = {0};
    assert(!sfSelect(streams, 1));
    for (int i = 0; i <= 120; ++i) {
        double t = 10 + i / 120.0;
        sfSample(streams, SFMetal, 1, 400, t);
        if (i % 2 == 0) sfSample(streams, SFMetal, 2, 5000, t);
    }
    const SFStream *s = sfSelect(streams, 11);
    assert(s->key == 2);
    near(sfMeasure(&s->history, 11, false).fps, 60);
    sfSample(streams, SFOpenGL, 1, 0, 11.9);
    assert(sfSelect(streams, 12.1)->source == SFOpenGL);
    assert(sfSelect(streams, 20)->source == SFOpenGL);
    puts("SimpleFPS timing tests passed");
}
