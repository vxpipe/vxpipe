#include "speech_opus_decoder.h"

#include <string.h>

static State *new_state(UnifexEnv *env, int sample_rate) {
  State *state = unifex_alloc_state(env);
  if (!state)
    return NULL;

  *state = (State){.sample_rate = sample_rate};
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

static UNIFEX_TERM decode(UnifexEnv *env, State *state, UnifexPayload *input) {
  // Count every attempt, including failures and later speech admission drops.
  state->position++;
  state->independent = true;
  state->decoded = false;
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

  if (decoded < 0) {
    unifex_payload_release(&output);
    return unifex_raise(env, (char *)opus_strerror(decoded));
  }

  if (decoded != samples) {
    unifex_payload_release(&output);
    return unifex_raise(env, "invalid decoded output size");
  }

  state->decoded = true;
  return decode_packet_result(env, &output);
}

UNIFEX_TERM decode_packet(UnifexEnv *env, State *state, UnifexPayload *input) {
  if (state->frozen || atomic_exchange(&state->busy, true))
    return unifex_raise(env, "decoder unavailable");

  UNIFEX_TERM result = decode(env, state, input);
  atomic_store(&state->busy, false);
  return result;
}

// libopus guarantees a contiguous, shallow-copyable decoder. Only copy its
// bytes within this NIF. Never export them or accept a binary for restore.
UNIFEX_TERM snapshot(UnifexEnv *env, State *state) {
  int size = opus_decoder_get_size(1);
  if (size <= 0 || size > 32768 || state->frozen ||
      atomic_exchange(&state->busy, true))
    return snapshot_result_error(env, "unavailable");

  OpusDecoder *bytes = state->decoded ? enif_alloc(size) : NULL;
  if (!bytes) {
    atomic_store(&state->busy, false);
    return snapshot_result_error(env, "unavailable");
  }

  State *copy = new_state(env, state->sample_rate);
  if (!copy) {
    enif_free(bytes);
    atomic_store(&state->busy, false);
    return snapshot_result_error(env, "unavailable");
  }

  copy->frozen = true;
  copy->decoder = memcpy(bytes, state->decoder, size);
  copy->position = state->position;
  state->decoded = false;
  atomic_store(&state->busy, false);

  UNIFEX_TERM result = snapshot_result_ok(env, copy->position, copy);
  unifex_release_state(env, copy);
  return result;
}

UNIFEX_TERM restore(UnifexEnv *env, State *state, State *copy) {
  if (!copy->frozen || state->frozen || state->sample_rate != copy->sample_rate ||
      atomic_exchange(&state->busy, true))
    return restore_result(env, "miss");

  // A snapshot is single-use. Release the large allocation on consumption
  // even if an old reference is still waiting for a BEAM garbage collection.
  bool next = !state->independent && copy->position == state->position + 1 &&
              !atomic_exchange(&copy->busy, true);
  if (next) {
    memcpy(state->decoder, copy->decoder, opus_decoder_get_size(1));
    enif_free(copy->decoder);
    copy->decoder = NULL;
    state->position = copy->position;
    state->decoded = false;
  }
  atomic_store(&state->busy, false);
  return restore_result(env, next ? "ok" : "miss");
}

void handle_destroy_state(UnifexEnv *env, State *state) {
  UNIFEX_UNUSED(env);

  if (state->frozen && state->decoder) {
    enif_free(state->decoder);
  } else if (state->decoder) {
    opus_decoder_destroy(state->decoder);
  }
}
