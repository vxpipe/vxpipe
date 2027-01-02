#pragma once

#include <stdatomic.h>
#include <stdbool.h>
#include <opus/opus.h>
#include <unifex/unifex.h>

typedef struct State State;

struct State {
  opus_int32 sample_rate;
  OpusDecoder *decoder;
  uint64_t position;
  atomic_bool busy;
  bool frozen;
  bool decoded;
  bool independent;
};

#include "_generated/speech_opus_decoder.h"
