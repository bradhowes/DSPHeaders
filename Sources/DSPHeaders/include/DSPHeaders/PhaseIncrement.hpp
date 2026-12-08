// Copyright © 2021-2026 Brad Howes. All rights reserved.

#pragma once

#include <cassert>
#include <cmath>

#include "DSPHeaders/DSP.hpp"
#include "DSPHeaders/Parameters/Float.hpp"

namespace DSPHeaders {

/**
 Source of an LFO phase increment, the amount of change to apply to the LFO at each render
 frame. If an LFO is running at 10 Hz and the sample rate is 44,100 then the phase increment
 would be 10 / 44,100 -- after 1 second of audio rendered, the LFO would have cycled 10 times.

 The phase increment is controlled via a runtime parameter that holds the frequency of the LFO.
 */
template <typename ValueType = AUValue>
class PhaseIncrement {
public:
  /**
   Create a new instance. For each frame of the render, the LFO changes by frequency / sampleRate which is
   usually fixed, but when the frequency parameter changes, it will be ramped so that it changes over N
   frames. We support that by performing a slightly more expensive 'live' calculation while ramping is in
   effect.

   @param frequency the parameter that holds the frequency of the LFO. For each frame of a render, the LFO
   changes
   @param sampleRate the sample rate of the rendered audio
   */
  PhaseIncrement(Parameters::Float& frequency, ValueType sampleRate) noexcept
  : frequency_{frequency}, sampleRate_{sampleRate} {}

  /**
   Update to a new sample rate.

   @param sampleRate the new value to use
   */
  void setSampleRate(ValueType sampleRate) noexcept {
    sampleRate_ = sampleRate;
    cachedFrequency_ = 0.0;
  }

  /// @returns the current phase increment value
  ValueType frameValue() noexcept {
    auto frequency = frequency_.frameValue();
    return frequency == cachedFrequency_ ? increment_ : updatedIncrement(frequency);
  }

  /// @returns the current phase increment value
  ValueType rampingFrameValue() noexcept {
    auto frequency = frequency_.rampingFrameValue();
    return frequency == cachedFrequency_ ? increment_ : updatedIncrement(frequency);
  }

private:
  ValueType updatedIncrement(ValueType frequency) noexcept {
    cachedFrequency_ = frequency;
    return increment_ = frequency / sampleRate_;
  }

  Parameters::Float& frequency_;
  ValueType sampleRate_;
  ValueType cachedFrequency_{0.0};
  ValueType increment_{0.0};
};

} // end namespace DSPHeaders
