// Copyright © 2021-2026 Brad Howes. All rights reserved.

#pragma once

#include <os/log.h>
#include <algorithm>
#include <atomic>
#include <cassert>
#include <functional>
#include <initializer_list>
#include <string>
#include <unordered_map>
#include <vector>

#include <AudioToolbox/AUParameters.h>

#include "DSPHeaders/BusBufferFacet.hpp"
#include "DSPHeaders/BusSampleBuffer.hpp"
#include "DSPHeaders/BusBuffers.hpp"
#include "DSPHeaders/Parameters/Base.hpp"
#include "DSPHeaders/Concepts.hpp"

/// Set to 1 to log event processing on the render thread. Logging there is not real-time safe, so this is meant only
/// for debugging. Because this header is part of a Clang module, define it as a compiler flag for the whole build
/// (for example `-DDSPHEADERS_RENDER_LOGGING=1`) rather than with a `#define` before including the header.
#ifndef DSPHEADERS_RENDER_LOGGING
#define DSPHEADERS_RENDER_LOGGING 0
#endif

namespace DSPHeaders {

/**
 Base template class for DSP kernels that provides common functionality. It uses the "Curiously Recurring Template
 Pattern (CRTP)" to interleave base functionality contained in this class with custom functionality from the derived
 class without the need for virtual dispatching.

 It is expected that the template parameter class T defines the following methods which this class will
 invoke at the appropriate times but without any virtual dispatching. The only one that is required is
 the `doRendering` method.

 - doRendering -- perform rendering of samples. There are two versions, one that provides the outputBus index and one that does
 not.
 - doSetImmediateParameterValue [optional] -- set a parameter value from within the render loop. The default action
 is to invoke the parameter's setImmediate method.
 - doSetPendingParameterValue [optional] -- set a paramete value from outside render loop (AUParameterTree)
 - doGetImmediateParameterValue [optional] -- read parameter value set by render loop
 - doGetPendingParameterValue [optional] -- read parameter value set outside render loop (AUParameterTree)
 - doMIDIEvent [optional] -- process MIDI v1 message
 - doRenderingStateChanged [optional] -- notification that the rendering state has changed

 Parameter changes are smoothed by ramping between the old and new values. Ramps advance once per render call, not per
 frame, and only for parameters that can ramp:

 - changes from the parameter tree (UI) ramp over `treeBasedRampDuration` render calls
 - `AURenderEventParameter` events from the host also ramp over `treeBasedRampDuration` render calls, even though
   Apple defines them as immediate changes. This deliberate smoothing avoids zipper noise from stepped automation,
   at the cost of the new value being reached up to `treeBasedRampDuration` render calls after the event's sample time.
   Pass a `treeBasedRampDuration` of 0 or 1 to `setRenderingFormat` to apply them (and UI changes) immediately.
 - `AURenderEventParameterRamp` events ramp over the host's requested duration, converted from frames to render calls
   with `rampFramesToRenderCalls`

 Note that an incompletely specified `KernelType` results in a _runtime_ error. One can also use the `ValidatedKernel` struct
 below to check that `EventProcessor<KernelType>` is valid at _compile time_, but due to CRTP this is not currently possible to do
 within `EventProcessor` itself.
 */
template <typename KernelType>
class EventProcessor {
public:
  using ParameterMap = std::unordered_map<AUParameterAddress, std::reference_wrapper<DSPHeaders::Parameters::Base>>;

  /// True if render-thread logging was enabled with `DSPHEADERS_RENDER_LOGGING`.
  static constexpr bool renderLoggingEnabled = DSPHEADERS_RENDER_LOGGING != 0;

  /**
   Construct new instance.

   @param name the name to use for logging
   */
  EventProcessor(std::string name) noexcept
  : log_{os_log_create(name.c_str(), "Kernel")}, derived_{static_cast<KernelType&>(*this)} {
    static_assert(IsViableKernelType<KernelType>, "KernelType must satisfy IsViableKernelType");
  }

  /**
   Construct new instance.

   @param log the logger to use for logging
   */
  EventProcessor(os_log_t _Nonnull log) noexcept
  : log_{log}, derived_{static_cast<KernelType&>(*this)} {
    static_assert(IsViableKernelType<KernelType>, "KernelType must satisfy IsViableKernelType");
  }

  /// The duration of the crossfade between processed and unprocessed samples when the bypass setting changes while
  /// rendering. Switching instantly would cause an audible click.
  static constexpr double bypassFadeSeconds = 0.01;

  /**
   Set the bypass mode. While rendering, the change crossfades over `bypassFadeSeconds` instead of switching
   instantly. Once fully bypassed, the kernel's rendering routines are not called at all.

   @param bypass if true disable filter processing and just copy samples from input to output
   */
  inline void setBypass(bool bypass) noexcept { bypassed_.store(bypass, std::memory_order_relaxed); }

  /// @returns true if effect is bypassed
  inline bool isBypassed() const noexcept { return bypassed_.load(std::memory_order_relaxed); }

  /// @returns true if actively rendering samples
  inline bool isRendering() const noexcept { return rendering_.load(std::memory_order_relaxed); }

  /// @returns true if actively ramping one or more parameters
  inline bool isRamping() const noexcept { return rampRemaining_ > 0; }

  /**
   Update kernel and buffers to support the given format.

   @param busCount the number of busses being used in the audio processing flow. For multi-bus outputs, only the first one will
   see MIDI and parameter value changes (see `render` below).
   @param format the sample format to expect
   @param maxFramesToRender the maximum number of frames to expect on input
   @param treeBasedRampDuration the number of render calls to ramp a parameter value change made outside the render
   thread or delivered by the host as an `AURenderEventParameter` event. Ramps advance once per render call, not per
   frame. A value of 0 or 1 applies those changes immediately.
   */
  void setRenderingFormat(NSInteger busCount, AVAudioFormat* _Nonnull format, AUAudioFrameCount maxFramesToRender,
                          AUAudioFrameCount treeBasedRampDuration = 16) noexcept {
    sampleRate_ = format.sampleRate;
    treeBasedRampDuration_ = treeBasedRampDuration;
    renderCounter_ = 0;

    auto channelCount{format.channelCount};

    // We want an internal buffer for each bus that we can generate output on. This is not strictly required since we
    // will be rendering one bus at a time, but doing so allows us to process the samples "in-place" and pass the buffer
    // to the audio unit without having to make a copy for the next element in the signal processing chain.
    while (outputBusses_.size() < size_t(busCount)) {
      outputBusses_.emplace_back();
      outputFacets_.emplace_back();
      internalOutputFacets_.emplace_back();
    }

    // Extra facet at end is reserved for `pullInputBlock` processing to hold input samples.
    // facets_.emplace_back();

    // Setup facets to have the right channel count so we do not allocate while rendering.
    for (auto& facet : outputFacets_) facet.setChannelCount(channelCount);
    for (auto& facet : internalOutputFacets_) facet.setChannelCount(channelCount);
    inputFacet_.setChannelCount(channelCount);

    // Setup sample buffers to have the right format and capacity. This is constant as long as rendering is active.
    for (size_t index = 0; index < outputBusses_.size(); ++index) {
      outputBusses_[index].allocate(format, maxFramesToRender);
      internalOutputFacets_[index].assignBufferList(outputBusses_[index].mutableAudioBufferList());
    }

    // Storage for the unprocessed samples during a bypass crossfade, so that it does not allocate while rendering.
    dryBuffers_.resize(channelCount);
    for (auto& buffer : dryBuffers_) buffer.assign(maxFramesToRender, 0.0);

    // Start each bus fully in the current bypass state. Only changes made while rendering are crossfaded.
    wetMix_.assign(outputBusses_.size(), isBypassed() ? 0.0 : 1.0);
    bypassFadeStep_ = AUValue(1.0 / std::max(1.0, sampleRate_ * bypassFadeSeconds));

    setRendering(true);
  }

  /// @returns current sample rate that is in effect
  inline double sampleRate() const noexcept { return sampleRate_; }

  /**
   Rendering has stopped. Free up any resources it used.
   */
  void deallocateRenderResources() noexcept {
    setRendering(false);
    for (auto& facet : outputFacets_) facet.unlink();
    for (auto& facet : internalOutputFacets_) facet.unlink();
    // The input facet may point into the bus buffers released below, so it must not stay linked to them.
    inputFacet_.unlink();
    for (auto& bus : outputBusses_) bus.release();
  }

  /**
   Process an AU parameter value change from the parameter tree. This is only called from the KernelBridge class to
   handle UI component changes.

   @param address the address of the parameter that changed
   @param value the new value for the parameter
   @returns `true` if the parameter is valid
   */
  inline bool setParameterValue(AUParameterAddress address, AUValue value) noexcept {
    return isRendering() ? setPendingParameterValue(address, value) : setImmediateParameterValue(address, value, 0);
  }

  /**
   Process an AU parameter value request from the parameter tree. This is only called from the KernelBridge class to
   handle UI component requests for values.

   @param address the address of the parameter
   @returns the value for the parameter
   */
  inline AUValue getParameterValue(AUParameterAddress address) const noexcept {
    return isRendering() ? getPendingParameterValue(address) : getImmediateParameterValue(address);
  }

  /**
   Process events and render a given number of frames. Events and rendering are interleaved when necessary so that
   event times align with samples. There is support for multiple output busses, but only the first one will be
   processed with MIDI and AUParameter changes. This is usually not an issue for AUv3 effects. This probably should change
   and be configurable or driven by type concept like other aspects of the rendering flow are.

   @param timestamp the timestamp of the first sample or the first event
   @param frameCount the number of frames to process
   @param outputBusNumber the bus to render (normally only 0)
   @param output the buffer to hold the rendered samples
   @param realtimeEventListHead pointer to the first AURenderEvent (may be null)
   @param pullInputBlock the closure to call to obtain upstream samples (should be NULL for instruments)
   @returns `noErr` on success, or `kAudioUnitErr_Uninitialized` if called before `setRenderingFormat`, after
   `deallocateRenderResources`, or for an output bus that was not set up
   */
  AUAudioUnitStatus processAndRender(const AudioTimeStamp* _Nonnull timestamp, UInt32 frameCount, NSInteger outputBusNumber,
                                     AudioBufferList* _Nonnull output, const AURenderEvent* _Nullable realtimeEventListHead,
                                     AURenderPullInputBlock _Nullable pullInputBlock) noexcept {
    // Hosts should not render without allocated resources, but some do briefly during setup or teardown. Without this
    // check, a render before the first `setRenderingFormat` would index an empty `outputBusses_`. A negative bus number
    // converts to a huge index, so it is rejected here as well.
    size_t outputBusIndex = size_t(outputBusNumber);
    if (!isRendering() || outputBusIndex >= outputBusses_.size()) [[unlikely]] {
      return kAudioUnitErr_Uninitialized;
    }

    // Get a buffer to use to read into if there is a `pullInputBlock`. We will also modify it in-place if necessary
    // use it for an output buffer if necessary.
    auto& outputBus{outputBusses_[outputBusIndex]};
    if (frameCount > outputBus.capacity()) [[unlikely]] {
      os_log_error(log_, "processAndRender END - too many frames: %u > %u", frameCount, outputBus.capacity());
      return kAudioUnitErr_TooManyFramesToProcess;
    }

    // Setup the rendering destination to properly use the internal buffer or the buffer attached to `output`.
    if (auto status = outputFacets_[outputBusIndex].assignBufferList(output, outputBus.mutableAudioBufferList());
        status != noErr) [[unlikely]] {
      os_log_error(log_, "processAndRender END - invalid output buffer list: %d", status);
      return status;
    }
    outputFacets_[outputBusIndex].setFrameCount(frameCount);

    if (pullInputBlock != nullptr) {
      // Pull input samples from upstream. If the output buffer we are given has no storage assigned to it, then we
      // will use our own and perform in-place rendering of the samples. This is detected and handled in the
      // `assignBufferList` method.
      //
      // * NOTE: this should only be used for filters, not for instruments.
      //
      // Both facets now refer to `output`, whose frame count was just set above, and `pullInput` sets it again before
      // pulling, so there is no need to set it here as well.
      // This cannot fail once the output facet has accepted the same buffer list, but check anyway.
      if (auto status = inputFacet_.assignBufferList(output, outputBus.mutableAudioBufferList()); status != noErr)
        [[unlikely]] {
        os_log_error(log_, "processAndRender END - invalid input buffer list: %d", status);
        return status;
      }

      AudioUnitRenderActionFlags actionFlags = 0;
      auto status = inputFacet_.pullInput(&actionFlags, timestamp, frameCount, outputBusNumber, pullInputBlock);
      if (status != noErr) [[unlikely]] {
        os_log_error(log_, "processAndRender END - invalid response from pullInputBlock: %d", status);
        return status;
      }
    } else {
      // No upstream input for this render. Drop any link from an earlier render so that the kernel and bypass do not
      // read that render's buffer list, which the host may have reused or freed.
      inputFacet_.unlink();
    }

    // Apply any paramter changes posted by the UI.
    checkForParameterValueChanges();

    render(outputBusNumber, timestamp, frameCount, realtimeEventListHead);

    return noErr;
  }

  /// @returns the ramp duration to use for UI changes
  AUAudioFrameCount treeBasedRampDuration() const noexcept { return treeBasedRampDuration_; }

  /**
   Convert a host ramp duration, which is in sample frames, into the number of render calls to ramp over. Parameter
   ramps advance once per render call, so a ramp lasts as many calls as it takes to cover its frames, rounded up.

   @param rampFrames the ramp duration in sample frames
   @param blockFrames the number of frames in the current render call
   @returns the ramp duration in render calls, or 0 for an immediate change
   */
  static constexpr AUAudioFrameCount rampFramesToRenderCalls(AUAudioFrameCount rampFrames,
                                                             AUAudioFrameCount blockFrames) noexcept {
    assert(blockFrames > 0);
    return rampFrames == 0 ? 0 : 1 + (rampFrames - 1) / blockFrames;
  }

  /// @returns the max number of render calls remaining in any parameter ramping.
  AUAudioFrameCount rampRemaining() const noexcept { return rampRemaining_; }

protected:
  /**
   Set the rendering state of the host.

   @param rendering if true the host is "transport" is moving and we are expected to render samples.
   */
  void setRendering(bool rendering) noexcept {
    os_log_info(log_, "setRendering - %d", rendering);
    if (rendering != rendering_) [[likely]] {
      rendering_.store(rendering, std::memory_order_relaxed);
      renderingStateChanged();
    }
  }

  /**
   Register one or more parameters.

   @param params the collection of parameters to register
   */
  void registerParameters(std::initializer_list<std::reference_wrapper<Parameters::Base>> params) noexcept {
    for (auto param : params) {
      registerParameter(param);
    }
  }

  /**
   Register one parameter.

   @param parameter the parameter to register
   */
  void registerParameter(Parameters::Base& parameter) {
    auto result = parameters_.emplace(parameter.address(), parameter);
    assert(result.second);
    if (result.second) parameterList_.push_back(parameter);
  }

  /**
   Obtain a `busBuffer` for the given bus.

   @param bus the bus to whose buffers will be pointed to
   @returns BusBuffers instance
   */
  // Other buses must use owned storage: a host's output buffer is valid only for its render call.
  BusBuffers busBuffers(size_t bus) noexcept { return internalOutputFacets_[bus].busBuffers(); }

  /**
   Visit registered parameters and see if they have a change pending from the AUParameterTree.

   @returns true if there was a new change
   */
  bool checkForParameterValueChanges() noexcept {
    auto changed = false;
    for (Parameters::Base& param : parameterList_) {
      changed |= param.checkForValueChange(treeBasedRampDuration_);
    }

    if (changed) {
      rampRemaining_ = std::max(treeBasedRampDuration_ - 1, rampRemaining_);
    } else if (rampRemaining_ > 0) {
      rampRemaining_ -= 1;
    }

    return changed;
  }

  os_log_t _Nonnull log_;

private:
  bool setPendingParameterValue(AUParameterAddress address, AUValue value) noexcept {
    os_log_info(log_, "setPendingParameterValue - %llu %f", address, value);
    if constexpr (HasSetPendingParameterValue<KernelType>) return derived_.doSetPendingParameterValue(address, value);
    auto pos = parameters_.find(address);
    return pos != parameters_.end() ? pos->second.get().setPending(value), true : false;
  }

  bool setImmediateParameterValue(AUParameterAddress address, AUValue value, AUAudioFrameCount duration) noexcept {
    // Called from the render thread for parameter events, so treat this as render-thread logging.
    if constexpr (renderLoggingEnabled) os_log_info(log_, "setImmediateParameterValue - %llu %f", address, value);
    if constexpr (HasSetImmediateParameterValue<KernelType>)
      return derived_.doSetImmediateParameterValue(address, value, duration);
    auto pos = parameters_.find(address);
    return pos != parameters_.end() ? pos->second.get().setImmediate(value, duration), true : false;
  }

  AUValue getPendingParameterValue(AUParameterAddress address) const noexcept {
    if constexpr (HasGetPendingParameterValue<KernelType>) return derived_.doGetPendingParameterValue(address);
    auto pos = parameters_.find(address);
    return pos != parameters_.end() ? pos->second.get().getPending() : 0.0;
  }

  AUValue getImmediateParameterValue(AUParameterAddress address) const noexcept {
    if constexpr (HasGetImmediateParameterValue<KernelType>) return derived_.doGetImmediateParameterValue(address);
    auto pos = parameters_.find(address);
    return pos != parameters_.end() ? pos->second.get().getImmediate() : 0.0;
  }

  void renderingStateChanged() noexcept {
    for (Parameters::Base& param : parameterList_) param.stopRamping();
    rampRemaining_ = 0;
    if constexpr (HasRenderingStateChangedT<KernelType>) derived_.doRenderingStateChanged(isRendering());
  }

  void render(NSInteger outputBusNumber, AudioTimeStamp const* _Nonnull timestamp, AUAudioFrameCount frameCount,
              AURenderEvent const* _Nullable events) noexcept {
    auto& outputFacet{outputFacets_[size_t(outputBusNumber)]};
    auto now = AUEventSampleTime(timestamp->mSampleTime);
    auto framesRemaining = frameCount;

    // For the first output bus, we allow for interleaving of MIDI and AUParameter value change events.
    // Additional busses are supported, but only first one will process the MIDI and AUParameter events.
    if (outputBusNumber == 0) {
      ++renderCounter_;

      while (framesRemaining > 0 && events != nullptr) [[unlikely]] {
        if constexpr (renderLoggingEnabled) {
          os_log_info(log_, "%lu %ld render now: %lld framesRemaining: %u", renderCounter_, outputBusNumber, now,
                      framesRemaining);
        }

        // See if there are frames to process before the next event. Here "time" is measured in samples, so we just need
        // to change type to convert between the two.
        auto eventSampleTime = events->head.eventSampleTime;
        auto framesBefore = AUAudioFrameCount(eventSampleTime < now ? 0 : eventSampleTime - now);

        if (framesBefore > 0) {
          auto framesToRender = std::min(framesBefore, framesRemaining);
          makeFrames(outputBusNumber, outputFacet, framesToRender, frameCount - framesRemaining);
          framesRemaining -= framesToRender;
          now += AUEventSampleTime(framesToRender);
        }

        // Process the events for the current time
        events = processEventsUntil(now, events, frameCount);
      }
    }

    if (framesRemaining > 0) {
      makeFrames(outputBusNumber, outputFacet, framesRemaining, frameCount - framesRemaining);
    }
  }

  inline void makeFrames(NSInteger outputBusNumber, BusBufferFacet& outputFacet, AUAudioFrameCount frameCount,
                         AUAudioFrameCount processed) {
    // This method may be called multiple times during one `processAndRender` call due to interleaved audio events
    // such as MIDI messages. We will generate in total `frameCount` + `processedFrameCount` samples, but maybe not in
    // one shot. As a result, we must adjust buffer pointers by the number of processed samples so far before we
    // let the kernel render into our buffers. The input buffers must move with them so that the kernel reads the
    // input samples for the same frames it is rendering.
    outputFacet.setOffset(processed);
    for (auto& facet : internalOutputFacets_) facet.setOffset(processed);
    if (inputFacet_.isLinked()) inputFacet_.setOffset(processed);

    // The amount of processed ("wet") signal in the output: 1.0 when active, 0.0 when bypassed, and in between while
    // crossfading after a bypass change.
    auto& wetMix{wetMix_[size_t(outputBusNumber)]};
    AUValue target = isBypassed() ? 0.0 : 1.0;

    if (wetMix == target) [[likely]] {
      if (target == 0.0) {
        writeDry(outputFacet, processed, frameCount);
      } else {
        renderWet(outputBusNumber, outputFacet, frameCount);
      }
    } else {
      crossfade(outputBusNumber, outputFacet, frameCount, wetMix, target);
    }
  }

  /**
   Write unprocessed samples to the output. If we have input samples from an upstream node, either use the sample
   buffers directly or copy samples over to the output buffer. Otherwise there is nothing to pass through, so emit
   silence rather than leaving whatever the output buffer held before. The output pointers are already offset to
   `processed`.
   */
  inline void writeDry(BusBufferFacet& outputFacet, AUAudioFrameCount processed, AUAudioFrameCount frameCount) noexcept {
    if (inputFacet_.isLinked()) {
      inputFacet_.copyInto(outputFacet, processed, frameCount);
    } else {
      outputFacet.busBuffers().clear(frameCount);
    }
  }

  /// Have the kernel write processed samples to the output.
  inline void renderWet(NSInteger outputBusNumber, BusBufferFacet& outputFacet, AUAudioFrameCount frameCount) noexcept {
    if constexpr(HasDoRenderingWithOutputBus<KernelType>) {
      derived_.doRendering(outputBusNumber, inputFacet_.busBuffers(), outputFacet.busBuffers(), frameCount);
    }
    else if constexpr(HasDoRendering<KernelType>) {
      derived_.doRendering(inputFacet_.busBuffers(), outputFacet.busBuffers(), frameCount);
    }
  }

  /**
   Blend unprocessed and processed samples, moving `wetMix` toward `target` by `bypassFadeStep_` per frame. A bypass
   change in the middle of a fade just reverses direction from the current mix, so there is no discontinuity.

   @param outputBusNumber the bus being rendered
   @param outputFacet the output buffers, already offset to the frames being rendered
   @param frameCount the number of frames to render
   @param wetMix the current mix for the bus, updated on return
   @param target the mix to move toward
   */
  void crossfade(NSInteger outputBusNumber, BusBufferFacet& outputFacet, AUAudioFrameCount frameCount, AUValue& wetMix,
                 AUValue target) noexcept {
    // Save the unprocessed samples first, since in-place rendering overwrites the input with the kernel's output.
    auto channelCount = std::min(outputFacet.channelCount(), dryBuffers_.size());
    if (inputFacet_.isLinked()) {
      auto ins = inputFacet_.busBuffers();
      for (size_t channel = 0; channel < channelCount; ++channel) {
        std::copy_n(ins[channel], frameCount, dryBuffers_[channel].data());
      }
    } else {
      for (size_t channel = 0; channel < channelCount; ++channel) {
        std::fill_n(dryBuffers_[channel].data(), frameCount, AUValue(0.0));
      }
    }

    renderWet(outputBusNumber, outputFacet, frameCount);

    auto step = target > wetMix ? bypassFadeStep_ : -bypassFadeStep_;
    auto outs = outputFacet.busBuffers();
    AUValue mix = wetMix;
    for (size_t channel = 0; channel < channelCount; ++channel) {
      auto out = outs[channel];
      auto dry = dryBuffers_[channel].data();
      mix = wetMix;
      for (AUAudioFrameCount frame = 0; frame < frameCount; ++frame) {
        mix += step;
        if ((step > 0.0 && mix > target) || (step < 0.0 && mix < target)) mix = target;
        out[frame] = dry[frame] + (out[frame] - dry[frame]) * mix;
      }
    }

    wetMix = mix;
  }

  /**
   Apply a parameter change from a render event.

   @param event the parameter event to apply
   @param duration the number of render calls to ramp over (0 or 1 for an immediate change)
   */
  void processEventParameterChange(const AUParameterEvent& event, AUAudioFrameCount duration) noexcept {
    if (setImmediateParameterValue(event.parameterAddress, event.value, duration) && duration > 0) {
      rampRemaining_ = std::max(duration - 1, rampRemaining_);
    }
  }

  AURenderEvent const* _Nullable processEventsUntil(AUEventSampleTime now, AURenderEvent const* _Nonnull event,
                                                    AUAudioFrameCount blockFrames) noexcept {
    if constexpr (renderLoggingEnabled) os_log_info(log_, "%lu processingEventsUntil BEGIN - %p", renderCounter_, event);
    while (event != nullptr && event->head.eventSampleTime <= now) {
      switch (event->head.eventType) {
        case AURenderEventParameter:
          if constexpr (renderLoggingEnabled) {
            os_log_info(log_, "AURenderEventParameter - %llu %f", event->parameter.parameterAddress,
                        event->parameter.value);
          }
          // Deliberately smoothed over the tree-based ramp duration instead of applied immediately. See the class
          // documentation.
          processEventParameterChange(event->parameter, treeBasedRampDuration_);
          break;

        case AURenderEventParameterRamp:
          if constexpr (renderLoggingEnabled) {
            os_log_info(log_, "AURenderEventParameterRamp - %llu %f %d", event->parameter.parameterAddress,
                        event->parameter.value, event->parameter.rampDurationSampleFrames);
          }
          processEventParameterChange(event->parameter,
                                      rampFramesToRenderCalls(event->parameter.rampDurationSampleFrames, blockFrames));
          break;

        case AURenderEventMIDI:
        case AURenderEventMIDISysEx:
          if constexpr (renderLoggingEnabled) {
            os_log_info(log_, "processingEventsUntil - MIDI v1 events %p - now: %lld event: %lld", event, now,
                        event->head.eventSampleTime);
          }
          if constexpr (HasMIDIEventV1<KernelType>) {
            derived_.doMIDIEvent(event->MIDI);
          }
          break;

        case AURenderEventMIDIEventList:
          if constexpr (renderLoggingEnabled) os_log_info(log_, "processingEventsUntil - ignoring MIDI v2 events");
          // TODO: handle MIDI v2 packets
          break;

        default:
          break;
      }
      event = event->head.next;
    }

    return event;
  }

  KernelType& derived_;
  std::vector<BusSampleBuffer> outputBusses_{};
  std::vector<BusBufferFacet> outputFacets_{};
  std::vector<BusBufferFacet> internalOutputFacets_{};
  BusBufferFacet inputFacet_{};
  AUAudioFrameCount treeBasedRampDuration_{0};
  AUAudioFrameCount rampRemaining_{0};

  std::atomic<bool> bypassed_{false};
  std::atomic<bool> rendering_{false};

  /// Per-bus amount of processed signal in the output. Only used by the render thread or when not rendering.
  std::vector<AUValue> wetMix_{};
  /// The change in `wetMix_` per frame while crossfading after a bypass change.
  AUValue bypassFadeStep_{1.0};
  /// Holds unprocessed samples during a crossfade, one buffer per channel sized to the maximum frame count.
  std::vector<std::vector<AUValue>> dryBuffers_{};

  double sampleRate_{};

  /// Registered parameters by address, for lookups from the parameter tree and render events.
  ParameterMap parameters_{};

  /// The same parameters in registration order, for the per-render-block walks. A contiguous vector is cheaper to
  /// iterate than the hash map. It only grows in `registerParameter`, never on the render thread.
  std::vector<std::reference_wrapper<Parameters::Base>> parameterList_{};
  unsigned long int renderCounter_{0};
};

/**
 A semi-hacky way to obtain compile-time errors for a Kernel class that is not configured correctly.
 Ideally this would be part of the `EventProcessor` template but that is not possible due to the use
 of CRTP since the traits defined in `T` require a complete type, but the use of CRTP results
 in an incomplete type until the type is closed.
 ```
 ValidatedKernel<MyKernel> _;
 ```
 */
template <IsViableKernelType T>
struct ValidatedKernel {};

} // end namespace DSPHeaders
