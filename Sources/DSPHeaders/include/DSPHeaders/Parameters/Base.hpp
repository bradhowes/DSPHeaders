// Copyright © 2022-2026 Brad Howes. All rights reserved.

#pragma once

#include <algorithm>
#include <atomic>
#include <cassert>

#include <AudioToolbox/AUParameters.h>

#include "DSPHeaders/Concepts.hpp"
#include "DSPHeaders/Parameters/Transformer.hpp"
#include "DSPHeaders/Types.hpp"

namespace DSPHeaders {

/**
 Namespace contains various classes for working with runtime kernel parameters -- values that can change while the kernel is
 rendering audio samples. Changes to a parameter's value come from outside the render thread, so special care is taken to
 not disrupt any state that the render thread may be accessing. It is the job of the EventProcessor kernel class to move any
 pending values into the render thread while kernel is not actively rendering.
 */
namespace Parameters {

/**
 Base class that manages a parameter value that can transition from one value to another over some number of sample frames.
 This is known as ramping. It does so in a thread-safe manner so that changes coming from AUParameterTree notifications
 (presumably from UI activity) do not modify state that may be in use in a rendering thread.

 A parameter can have an internal representation that differs from an external (UI) one. The parameter holds two
 attributes, `transformIn_` and `transformOut_`, that perform the conversion from external representation to internal
 one (`transformIn`) and the opposite (`transformOut`) for making an external value from the internal representation.
 */
class Base {
public:
  using ValueTransformer = AUValue (*)(AUValue);

  /// @returns unique address of this parameter
  AUParameterAddress address() const noexcept { return address_; }

  /// @returns true if parameter supports ramping
  bool canRamp() const noexcept { return canRamp_; }

  /**
   Cancel any active ramping.

   Note: this should only be invoked from the render thread or when the render thread is not running.
   */
  void stopRamping() noexcept {
    if (rampRemaining_ > 0) {
      rampRemaining_ = 0;
      value_ = pendingValue_.load(std::memory_order_relaxed);
      rampTarget_ = value_;
    }
  }

  /// @returns true if ramping is in effect
  bool isRamping() const noexcept { return rampRemaining_ > 0; }

  /**
   @returns the number of ramp increments remaining before the parameter value reaches the ramp target
   */
  AUAudioFrameCount rampRemaining() const noexcept { return rampRemaining_; }

  /**
   Set a new value that comes from outside render thread. It will be seen at the start of the next
   render pass.

   @param value the new value to use
   */
  void setPending(AUValue value) noexcept {
    pendingValue_.store(transformIn_(value), std::memory_order_relaxed);
  }

  /**
   Obtain the last value set via `setPending`.

   @returns last pending value set
   */
  AUValue getPending() const noexcept { return transformOut_(pendingValue_.load(std::memory_order_relaxed)); }

  /**
   Set a new value that comes from the render thread via `AURenderEventParameter` or `AURenderEventParameterRamp`.
   Since we are in the render thread, we can safely set the ramping now.

   @param value the new value to use
   @param duration the number of frames to transition over
   */
  void setImmediate(AUValue value, AUAudioFrameCount duration) noexcept {
    value = transformIn_(value);
    pendingValue_.store(value, std::memory_order_relaxed);
    startRamp(value, duration);
  }

  /**
   Obtain the last value set via `setImmediate`. Note that this is the same as `getPending`.

   @returns the last pending value set
   */
  AUValue getImmediate() const noexcept { return transformOut_(pendingValue_.load(std::memory_order_relaxed)); }

  /**
   Check if there is a new value to ramp to that was set via `setPending` and if so move to it. Only to be done from the
   render thread.

   @param duration the number of frames to transition over to a new value if there is one pending
   @returns `true` if there was a change in value
   */
  bool checkForValueChange(AUAudioFrameCount duration) noexcept {
    auto pending = pendingValue_.load(std::memory_order_relaxed);
    auto changed = pending != rampTarget_;
    if (changed) { startRamp(pending, duration); }
    return changed;
  }

  /**
   @returns the current parameter value. This may not be the last set value if ramping is in effect. Note that it does not
   perform ramping (it is idempotent).
   */
  AUValue frameValue() const noexcept { return value_; }

  /// @returns the final or target value after any ramping has taken place.
  AUValue targetValue() const noexcept { return rampTarget_; }

  /**
   Fetch the current frame value. If ramping is in effect, then the value will be the next one that is closer to the true
   value of the parameter. Otherwise, it is just the (final) parameter value. This is usually what one should use in audio
   kernels for a smooth transition in value changes.

   However, when dealing with multi-channel busses, care must be taken to ensure that the ramped values apply to all channels
   simultaneously, and not per-channel. An easy solution is to always iterate over the requested frame count and then iterate
   over the channels in the bus being rendered.

   Alternatively, one could have a dedicated buffer allocated and resized at `EventProcessor::setRenderingFormat` to hold
   `maxFramesToRender` values, then in the `doRendering` method fill the buffer with values from `rampingFrameValue` and use
   the buffered values in the sample generation when iterating over each channel. That way the channels have samples generated
   from the same parameter values.

   @returns the next parameter value if ramping or else the last set value.
   */
  AUValue rampingFrameValue() noexcept {
    if (rampRemaining_ > 0) [[unlikely]] {
      value_ = --rampRemaining_ > 0 ? (value_ + rampDelta_) : rampTarget_;
    }
    return value_;
  }

protected:
  /**
   Construct a new parameter.

   @param address the AUParameterAddress for the parameter
   @param value the starting value for the parameter
   @param canRamp if `true` then a parameter change will happen over some number of frames
   @param forward a transformation to apply to incoming values before storing in the parameter
   @param reverse a transformation to apply to a held value before it is returned to a caller
   */
  Base(AUParameterAddress address, AUValue value, bool canRamp, ValueTransformer forward, ValueTransformer reverse) noexcept :
    address_{address}, value_{forward(value)}, rampTarget_{value_}, transformIn_{forward}, transformOut_{reverse},
  canRamp_{canRamp} {
    assert(transformIn_ && transformOut_);
    pendingValue_.store(value_, std::memory_order_relaxed);
  }

private:
  void startRamp(AUValue pendingValue, AUAudioFrameCount duration) noexcept {
    rampTarget_ = pendingValue;
    if (!canRamp_ || duration <= 1 || rampTarget_ == value_) {
      value_ = rampTarget_;
      rampDelta_ = 0.0;
      rampRemaining_ = 0;
    } else {
      rampDelta_ = (rampTarget_ - value_) / AUValue(duration);
      rampRemaining_ = duration;
    }
  }

  /// The address of the parameter.
  AUParameterAddress address_;

  /// The current value of the parameter which may be updated by a ramp, so it may not reflect the true value of the
  /// parameter. That is always `rampTarget_`, even for parameters that do not support ramping.
  AUValue value_;

  /// The destination for the active ramp. This is the ultimate value of the parameter. This should only be manipulated by the
  /// rendering thread.
  AUValue rampTarget_;

  /// The change to apply to the parameter in `rampingFrameValue`. This should only be manipulated by the rendering
  /// thread or when there is no rendering being done.
  AUValue rampDelta_{0.0};

  /// The number of frames left while ramping the parameter to a new value. This should only be manipulated by the rendering
  /// thread or when there is no rendering being done.
  AUAudioFrameCount rampRemaining_{0};

  /// The value to apply in the next render pass if != rampTarget_.
  std::atomic<AUValue> pendingValue_;

  /// How to transform external values to internal representation used by the kernel.
  ValueTransformer transformIn_;

  /// How to transform kernel values to external representation.
  ValueTransformer transformOut_;

  /// Holds `true` if the parameter supports ramping. Boolean values do not, for instance.
  bool canRamp_;
};

} // end namespace Parameters

} // end namespace DSPHeaders
