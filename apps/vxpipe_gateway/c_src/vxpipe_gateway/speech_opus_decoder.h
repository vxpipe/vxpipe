#pragma once

#include <stdatomic.h>
#include <stdbool.h>
#include <opus/opus.h>
#include <unifex/unifex.h>

typedef struct State State;

struct State {
  opus_int32 sample_rate;
  OpusDecoder *decoder;
  atomic_bool busy;
  uint64_t position;
  bool pending;
  bool consumer;
  State *window;
  struct Window *slots;
};

#include "_generated/speech_opus_decoder.h"
