#ifndef REDSCREEN_CORE_H
#define REDSCREEN_CORE_H

#include <limits.h>
#include <stdint.h>

typedef struct {
    double elapsed;
    double duration;
    double aspect;
    double rate;
    double volume;
    double unmuted_volume;
    int64_t selected;
    int64_t count;
    uint32_t phase;
    uint32_t playing;
} RSPlayback;

enum {
    RS_EMPTY, RS_LOADING, RS_READY, RS_FAILED
};

enum {
    RS_SELECT, RS_PREPARED, RS_ERROR, RS_SIZE, RS_TOGGLE, RS_SAMPLE,
    RS_SEEK, RS_END, RS_SPEED, RS_VOLUME, RS_MUTE, RS_REINDEX, RS_CLEAR
};

enum {
    RS_AUTO, RS_FILL, RS_FIT
};

RSPlayback rs_initial(void);
RSPlayback rs_update(RSPlayback state, uint32_t command, int64_t index,
                     int64_t count, double value, double extra);
int64_t rs_neighbor(RSPlayback state, int64_t offset);
uint32_t rs_scaling(uint32_t mode, double source_aspect, double target_aspect);

#endif
