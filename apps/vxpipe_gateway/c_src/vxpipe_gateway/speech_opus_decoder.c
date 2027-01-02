#include "speech_opus_decoder.h"

#include <string.h>

// Enough for 200 ms of jitter at 10 ms/packet plus four packets of slack.
// Keep the original compressed packet in the room path for every miss.
#define CAPACITY 24
#define MAX_PACKET 1275
#define MAX_PCM (960 * sizeof(opus_int16))
#define MAX_STATE 32768

typedef struct {
  uint64_t position;
  size_t packet_size;
  size_t pcm_size;
  unsigned char packet[MAX_PACKET];
  unsigned char pcm[MAX_PCM];
  unsigned char decoder[];
} Snapshot;

struct Window {
  atomic_bool retired;
  atomic_bool busy[CAPACITY];
  Snapshot *entries[CAPACITY];
};

static State *new_state(UnifexEnv *env, int rate) {
  State *state = unifex_alloc_state(env);
  if (!state)
    return NULL;
  *state = (State){.sample_rate = rate};
  atomic_init(&state->busy, false);
  return state;
}

UNIFEX_TERM create(UnifexEnv *env, int sample_rate) {
  State *state = new_state(env, sample_rate);
  if (!state)
    return unifex_raise(env, "decoder allocation failed");
  int error = OPUS_OK;
  state->decoder = opus_decoder_create(sample_rate, 1, &error);

  if (error != OPUS_OK) {
    unifex_release_state(env, state);
    return unifex_raise(env, (char *)opus_strerror(error));
  }

  UNIFEX_TERM result = create_result(env, state);
  unifex_release_state(env, state);
  return result;
}

static State *new_window(UnifexEnv *env, int rate) {
  struct Window *slots = enif_alloc(sizeof(*slots));
  if (!slots)
    return NULL;

  atomic_init(&slots->retired, false);
  for (int i = 0; i < CAPACITY; ++i) {
    slots->entries[i] = NULL;
    atomic_init(&slots->busy[i], false);
  }
  State *window = new_state(env, rate);
  if (!window) {
    enif_free(slots);
    return NULL;
  }
  window->slots = slots;
  return window;
}

// Only the window resource crosses processes. It cannot be used as a decoder.
// Reserve an empty slot without waiting, and keep it private until offer().
// Both byte strings come directly from this successful decoder invocation.
static void stage(UnifexEnv *env, State *state, UnifexPayload *packet,
                  UnifexPayload *pcm) {
  int size = opus_decoder_get_size(1);
  if (size <= 0 || size > MAX_STATE || !packet->size || packet->size > MAX_PACKET ||
      !pcm->size || pcm->size > MAX_PCM || state->consumer ||
      (state->sample_rate != 16000 && state->sample_rate != 48000))
    return;

  if (state->position == 1)
    state->window = new_window(env, state->sample_rate);
  if (!state->window)
    return;

  struct Window *slots = state->window->slots;
  int i = (state->position - 1) % CAPACITY;
  if (atomic_load(&slots->retired) || atomic_exchange(&slots->busy[i], true))
    return;

  Snapshot *entry = slots->entries[i];
  if (!entry) {
    entry = enif_alloc(sizeof(*entry) + size);
    if (entry)
      entry->position = 0;
    slots->entries[i] = entry;
  }

  if (!entry || entry->position) {
    atomic_store(&slots->busy[i], false);
    return;
  }
  entry->packet_size = packet->size;
  entry->pcm_size = pcm->size;
  memcpy(entry->packet, packet->data, packet->size);
  memcpy(entry->pcm, pcm->data, pcm->size);
  state->pending = true;
}

static void detach(UnifexEnv *env, State *state) {
  if (state->window) {
    atomic_store(&state->window->slots->retired, true);
    unifex_release_state(env, state->window);
    state->window = NULL;
    state->pending = false;
  }
}

static UNIFEX_TERM decode(UnifexEnv *env, State *state, UnifexPayload *input,
                           bool candidate) {
  // Count attempts, including failed packets and later speech admission drops.
  state->position++;
  int samples =
      opus_packet_get_nb_samples(input->data, input->size, state->sample_rate);

  if (samples < 0) {
    return unifex_raise(env, (char *)opus_strerror(samples));
  }

  UnifexPayload output;
  if (!unifex_payload_alloc(env, UNIFEX_PAYLOAD_BINARY,
                            samples * sizeof(opus_int16), &output))
    return unifex_raise(env, "PCM allocation failed");
  int decoded = opus_decode(state->decoder, input->data, input->size,
                            (opus_int16 *)output.data, samples, 0);

  if (decoded != samples) {
    unifex_payload_release(&output);
    return unifex_raise(env, decoded < 0 ? (char *)opus_strerror(decoded)
                                        : "invalid decoded output size");
  }

  if (candidate)
    stage(env, state, input, &output);
  return decode_packet_result(env, &output);
}

static UNIFEX_TERM run_decoder(UnifexEnv *env, State *state,
                                UnifexPayload *input, bool candidate) {
  if (!state->decoder || atomic_exchange(&state->busy, true))
    return unifex_raise(env, "decoder unavailable");

  if (state->window && (!candidate || state->pending))
    detach(env, state);

  UNIFEX_TERM result = decode(env, state, input, candidate);
  if (state->window && !state->pending)
    detach(env, state);
  atomic_store(&state->busy, false);
  return result;
}

UNIFEX_TERM decode_packet(UnifexEnv *env, State *state, UnifexPayload *input) {
  return run_decoder(env, state, input, false);
}

UNIFEX_TERM decode_candidate(UnifexEnv *env, State *state, UnifexPayload *input) {
  return run_decoder(env, state, input, true);
}

// Copy the complete post-decode state only after speech admission. libopus
// guarantees the decoder is contiguous and shallow-copyable.
UNIFEX_TERM offer(UnifexEnv *env, State *state) {
  if (!state->decoder || atomic_exchange(&state->busy, true))
    return offer_result_error(env, "unavailable");

  UNIFEX_TERM result;
  if (state->pending && !atomic_load(&state->window->slots->retired)) {
    struct Window *slots = state->window->slots;
    int i = (state->position - 1) % CAPACITY;
    Snapshot *entry = slots->entries[i];
    memcpy(entry->decoder, state->decoder, opus_decoder_get_size(1));
    entry->position = state->position;
    state->pending = false;
    atomic_store(&slots->busy[i], false);
    result = offer_result_ok(env, state->window, state->position);
  } else {
    result = offer_result_error(env, "unavailable");
  }
  atomic_store(&state->busy, false);
  return result;
}

UNIFEX_TERM reuse(UnifexEnv *env, State *state, State *window,
                  uint64_t position, UnifexPayload *packet) {
  struct Window *slots = window->slots;
  if (!slots || !state->decoder || !position ||
      state->sample_rate != window->sample_rate ||
      atomic_load(&slots->retired) || atomic_exchange(&state->busy, true))
    return reuse_result_error(env, "unavailable");

  int i = (position - 1) % CAPACITY;
  UNIFEX_TERM result;
  if (state->position + 1 != position ||
      (state->position && (!state->consumer || state->window != window)) ||
      atomic_exchange(&slots->busy[i], true)) {
    result = reuse_result_error(env, "unavailable");
  } else {
    Snapshot *entry = slots->entries[i];
    UnifexPayload output;
    if (entry && entry->position == position &&
        packet->size == entry->packet_size &&
        !memcmp(packet->data, entry->packet, entry->packet_size) &&
        unifex_payload_alloc(env, UNIFEX_PAYLOAD_BINARY, entry->pcm_size, &output)) {
      memcpy(output.data, entry->pcm, entry->pcm_size);
      memcpy(state->decoder, entry->decoder, opus_decoder_get_size(1));
      if (!state->consumer) {
        unifex_keep_state(env, window);
        state->window = window;
        state->consumer = true;
      }
      state->position = position;
      entry->position = 0;
      result = reuse_result_ok(env, &output);
    } else {
      result = reuse_result_error(env, "unavailable");
    }
    atomic_store(&slots->busy[i], false);
  }
  atomic_store(&state->busy, false);
  return result;
}

UNIFEX_TERM retire(UnifexEnv *env, State *state) {
  if (state->slots)
    atomic_store(&state->slots->retired, true);
  return retire_result(env, "ok");
}

void handle_destroy_state(UnifexEnv *env, State *state) {
  if (state->decoder)
    opus_decoder_destroy(state->decoder);
  if (state->window)
    unifex_release_state(env, state->window);
  if (state->slots) {
    for (int i = 0; i < CAPACITY; ++i) {
      if (state->slots->entries[i])
        enif_free(state->slots->entries[i]);
    }
    enif_free(state->slots);
  }
}
