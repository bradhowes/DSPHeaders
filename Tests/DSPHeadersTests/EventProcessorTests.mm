// Copyright © 2021-2024 Brad Howes. All rights reserved.

#import <XCTest/XCTest.h>
#import <algorithm>
#import <cmath>

#import "DSPHeaders/DSP.hpp"
#import "DSPHeaders/EventProcessor.hpp"
#import "DSPHeaders/Parameters/Float.hpp"

using namespace DSPHeaders;

struct MockEffect : public EventProcessor<MockEffect>
{
  using super = EventProcessor<MockEffect>;

  MockEffect() : super("mock") {
    registerParameter(param_);
  }

  void setRenderingFormat(NSInteger busCount, AVAudioFormat* _Nonnull format, AUAudioFrameCount maxFramesToRender,
                          AUValue treeBasedRampDuration = 0.016) noexcept {
    super::setRenderingFormat(busCount, format, maxFramesToRender, treeBasedRampDuration);
  }

  bool doSetImmediateParameterValue(AUParameterAddress address, AUValue value, AUAudioFrameCount duration) {
    if (address == 1) param_.setImmediate(value, duration);
    return address == 1;
  }

  bool doSetPendingParameterValue(AUParameterAddress address, AUValue value) {
    if (address == 1) param_.setPending(value);
    return address == 1;
  }

  AUValue doGetImmediateParameterValue(AUParameterAddress address) const {
    return address == 1 ? param_.getImmediate() : 0.0;
  }

  AUValue doGetPendingParameterValue(AUParameterAddress address) const {
    return address == 1 ? param_.getPending() : 0.0;
  }

  void doParameterChanged(AUParameterAddress address) {
    changedAddresses_.push_back(address);
  }

  void doRendering(BusBuffers, BusBuffers, AUAudioFrameCount frameCount) {
    frameCounts_.push_back(frameCount);
    AUValue value{0.0};
    while (frameCount-- > 0)
      value = param_.rampingFrameValue();
    paramValues_.push_back(value);
  }

  bool checkForTreeBasedParameterChanges() { return super::checkForParameterValueChanges(); }

  Parameters::Float param_{1, 0.0};
  std::vector<AUAudioFrameCount> paramValues_{};
  std::vector<AUAudioFrameCount> frameCounts_{};
  std::vector<AUParameterAddress> changedAddresses_{};
};

// To validate the API of the MockEffect
ValidatedKernel<MockEffect> _mockEffect_minMockEffect;

/// Kernel with several parameters that relies on the default parameter handling in `EventProcessor`.
struct MultiParameterEffect : public EventProcessor<MultiParameterEffect>
{
  using super = EventProcessor<MultiParameterEffect>;

  MultiParameterEffect() : super("multi") {
    registerParameters({first_, second_, third_});
  }

  void doRendering(BusBuffers, BusBuffers, AUAudioFrameCount) {}

  bool checkForTreeBasedParameterChanges() { return super::checkForParameterValueChanges(); }

  /// Records each changed parameter along with its current and target values at the time of the notification.
  void doParameterChanged(AUParameterAddress address) {
    auto& param{address == 1 ? first_ : address == 2 ? second_ : third_};
    changes_.push_back({address, param.frameValue(), param.targetValue()});
  }

  struct Change {
    AUParameterAddress address;
    AUValue frameValue;
    AUValue targetValue;
  };

  Parameters::Float first_{1, 0.0, false};
  Parameters::Float second_{2, 0.0, false};
  Parameters::Float third_{3, 0.0};
  std::vector<Change> changes_{};
};

/// A multi-output instrument that writes an effects send while rendering its main bus.
struct MultiBusInstrument : public EventProcessor<MultiBusInstrument>
{
  using super = EventProcessor<MultiBusInstrument>;

  MultiBusInstrument() : EventProcessor("multi-bus") {
    registerParameter({first_});
  }

  BusBuffers busForTest() { return busBuffers(2); }

  bool checkForTreeBasedParameterChanges() { return super::checkForParameterValueChanges(); }

  void doRendering(NSInteger bus, BusBuffers, BusBuffers, AUAudioFrameCount frameCount) {
    if (bus != 0) return;
    auto send = busBuffers(2);
    for (size_t channel = 0; channel < send.size(); ++channel) {
      auto samples = send.channel(channel, frameCount);
      for (auto& sample : samples) sample = 0.25f;
    }
  }

  Parameters::Float first_{1, 0.0, true};
};

/// A two-bus instrument with its own interleaving that also processes events and UI changes on bus 1, leaving bus 0 to
/// the default implementation.
struct CustomInterleaving : public EventProcessor<CustomInterleaving>
{
  using super = EventProcessor<CustomInterleaving>;

  CustomInterleaving() : super("custom-interleaving") {
    registerParameter({first_});
  }

  void doRendering(NSInteger bus, BusBuffers, BusBuffers, AUAudioFrameCount frameCount) noexcept {
    renderedBusses_.push_back(bus);
  }

  void doInterleavedRendering(NSInteger bus, AudioTimeStamp const* _Nonnull timestamp,
                              AUAudioFrameCount frameCount, AURenderEvent const* _Nullable events) noexcept {
    ++interleavedRenderCalls_;
    if (bus == 0) {
      super::interleavedRendering(bus, timestamp, frameCount, events);
      return;
    }

    // Apply everything due in this render call up front, then render the whole block at once.
    super::checkForParameterValueChanges();
    super::processEventsUntil(AUEventSampleTime(timestamp->mSampleTime) + frameCount - 1, events);
    super::makeFrames(bus, frameCount, 0);
  }

  Parameters::Float first_{1, 0.0, true};
  int interleavedRenderCalls_{0};
  std::vector<NSInteger> renderedBusses_{};
};

/// A kernel whose `doInterleavedRendering` takes non-const pointers cannot accept the `const` ones `EventProcessor` passes.
struct NonConstInterleaving {
  void doInterleavedRendering(NSInteger, AudioTimeStamp*, AUAudioFrameCount, AURenderEvent*) noexcept {}
};

static_assert(HasDoInterleavedRendering<CustomInterleaving>);
static_assert(!HasDoInterleavedRendering<NonConstInterleaving>);

@interface EventProcessorTests : XCTestCase
@property MockEffect* effect;
@end

@implementation EventProcessorTests {
  AUValue epsilon;
}

- (void)setUp {
  epsilon = 1.0E-6;
  self.effect = new MockEffect();
  [self setRenderingFormat];
}

- (void)setRenderingFormat {
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
  AUAudioFrameCount maxFrames = 512;
  self.effect->setRenderingFormat(1, format, maxFrames);
}

- (void)tearDown {
  delete self.effect;
}

/// Enable bypass before rendering starts, so it takes effect immediately instead of crossfading.
- (void)startBypassed {
  self.effect->deallocateRenderResources();
  self.effect->setBypass(true);
  [self setRenderingFormat];
}

- (void)testAuxiliaryBusDoesNotRetainHostBuffers {
  MultiBusInstrument instrument;
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
  AUAudioFrameCount frames = 512;
  instrument.setRenderingFormat(3, format, frames);

  AVAudioPCMBuffer* oldOutput = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:frames];
  auto oldList = oldOutput.mutableAudioBufferList;
  for (UInt32 channel = 0; channel < oldList->mNumberBuffers; ++channel) {
    std::fill_n(static_cast<AUValue*>(oldList->mBuffers[channel].mData), frames, 7.0f);
  }
  AudioTimeStamp timestamp{};
  XCTAssertEqual(instrument.processAndRender(&timestamp, frames, 2, oldList, nullptr, nullptr), noErr);

  AVAudioPCMBuffer* mainOutput = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:frames];
  AUParameterEvent event{};
  event.eventSampleTime = 100;
  auto eventList = reinterpret_cast<AURenderEvent*>(&event);
  eventList->head.eventType = AURenderEventParameter;
  XCTAssertEqual(instrument.processAndRender(&timestamp, frames, 0, mainOutput.mutableAudioBufferList, eventList, nullptr),
                 noErr);

  // Bus 0 must never write to the host's earlier bus 2 buffer.
  for (UInt32 channel = 0; channel < oldList->mNumberBuffers; ++channel) {
    auto samples = static_cast<AUValue*>(oldList->mBuffers[channel].mData);
    XCTAssertEqual(std::count(samples, samples + frames, 7.0f), frames);
  }

  auto send = instrument.busForTest();
  for (size_t channel = 0; channel < send.size(); ++channel) {
    // makeFrames offsets the auxiliary facets; the final slice starts at 100.
    auto samples = send.channel(channel, frames - 100);
    XCTAssertEqual(std::count(samples.begin(), samples.end(), 0.25f), frames - 100);
  }
}

- (void)testInit {
  XCTAssertTrue(self.effect->isRendering());
}

- (void)testAllRegisteredParametersAreChecked {
  MultiParameterEffect effect;
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
  effect.setRenderingFormat(1, format, 512);

  // Pending changes from the parameter tree on every registered parameter are seen in one render-block check.
  XCTAssertTrue(effect.setParameterValue(1, 0.25));
  XCTAssertTrue(effect.setParameterValue(2, 0.5));
  XCTAssertTrue(effect.setParameterValue(3, 1.0));
  XCTAssertTrue(effect.checkForTreeBasedParameterChanges());
  XCTAssertEqual(effect.first_.rampingFrameValue(), 0.25);
  XCTAssertEqual(effect.second_.rampingFrameValue(), 0.5);
  XCTAssertTrue(effect.third_.isRamping());

  // Stopping rendering stops the ramp on every registered parameter, leaving each at its pending value.
  effect.deallocateRenderResources();
  XCTAssertFalse(effect.third_.isRamping());
  XCTAssertEqual(effect.third_.rampingFrameValue(), 1.0);

  // Lookups by address still work, including for an unknown address.
  XCTAssertEqual(effect.getParameterValue(2), 0.5);
  XCTAssertFalse(effect.setParameterValue(99, 1.0));
}

- (void)testOnlyCheckForParameterChangesOnBus0 {
  MultiBusInstrument instrument;
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
  AUAudioFrameCount frames = 512;
  instrument.setRenderingFormat(3, format, frames);

  XCTAssertTrue(instrument.setParameterValue(1, 9999.0));

  AVAudioPCMBuffer* oldOutput = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:frames];
  auto oldList = oldOutput.mutableAudioBufferList;
  for (UInt32 channel = 0; channel < oldList->mNumberBuffers; ++channel) {
    std::fill_n(static_cast<AUValue*>(oldList->mBuffers[channel].mData), frames, 7.0f);
  }
  AudioTimeStamp timestamp{};
  XCTAssertEqual(instrument.processAndRender(&timestamp, frames, 2, oldList, nullptr, nullptr), noErr);
  XCTAssertFalse(instrument.first_.isRamping());

  AVAudioPCMBuffer* mainOutput = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:frames];
  AUParameterEvent event{};
  event.eventSampleTime = 100;
  auto eventList = reinterpret_cast<AURenderEvent*>(&event);
  eventList->head.eventType = AURenderEventParameter;
  XCTAssertEqual(instrument.processAndRender(&timestamp, frames, 0, mainOutput.mutableAudioBufferList, eventList, nullptr),
                 noErr);
  XCTAssertTrue(instrument.first_.isRamping());
}

- (void)testRenderLoggingDisabledByDefault {
  XCTAssertFalse(MockEffect::renderLoggingEnabled);
}

- (void)testBypass {
  XCTAssertFalse(self.effect->isBypassed());
  self.effect->setBypass(true);
  XCTAssertTrue(self.effect->isBypassed());
  self.effect->setBypass(false);
  XCTAssertFalse(self.effect->isBypassed());
}

- (void)testRenderingState {
  XCTAssertTrue(self.effect->isRendering());
  self.effect->deallocateRenderResources();
  XCTAssertFalse(self.effect->isRendering());
}

AURenderPullInputBlock mockPullInput = ^(AudioUnitRenderActionFlags* actionFlags, const AudioTimeStamp *timestamp,
                                         AUAudioFrameCount frameCount, NSInteger inputBusNumber,
                                         AudioBufferList* inputData) {
  auto bufferCount = inputData->mNumberBuffers;
  XCTAssertEqual(bufferCount, 2);
  for (int bufferIndex = 0; bufferIndex < bufferCount; ++bufferIndex) {
    auto& buffer = inputData->mBuffers[bufferIndex];
    auto numberOfChannels = buffer.mNumberChannels;
    XCTAssertEqual(numberOfChannels, 1);
    auto bufferSize = buffer.mDataByteSize;
    XCTAssertEqual(sizeof(AUValue) * frameCount, bufferSize);
    auto ptr = static_cast<AUValue*>(buffer.mData);
    for (int frameIndex = 0; frameIndex < frameCount; ++frameIndex) {
      ptr[frameIndex] = frameIndex;
    }
  }

  return 0;
};

- (void)testProcessAndRenderNoPullInput {
  [self startBypassed];
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
  AUAudioFrameCount maxFrames = 512;

  AudioTimeStamp timestamp = AudioTimeStamp();

  // Test without a pullInput routine
  AUAudioFrameCount frames = maxFrames;
  AVAudioPCMBuffer* buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:maxFrames];
  AudioBufferList* outputData = [buffer mutableAudioBufferList];
  auto status = self.effect->processAndRender(&timestamp, frames, 0, outputData, nullptr, nullptr);
  XCTAssertEqual(status, 0);
  XCTAssertTrue(self.effect->frameCounts_.empty());

  AudioBuffer& left = outputData->mBuffers[0];
  XCTAssertEqual(left.mNumberChannels, 1);
  XCTAssertEqual(left.mDataByteSize, maxFrames * sizeof(AUValue));

  AudioBuffer& right = outputData->mBuffers[1];
  XCTAssertEqual(right.mNumberChannels, 1);
  XCTAssertEqual(right.mDataByteSize, maxFrames * sizeof(AUValue));
}

/// Kernel that outputs silence, so in a crossfade the output is the unprocessed input scaled by (1 - wet mix).
struct SilenceEffect : public EventProcessor<SilenceEffect>
{
  using super = EventProcessor<SilenceEffect>;

  SilenceEffect() : super("silence") {}

  void doRendering(BusBuffers, BusBuffers outs, AUAudioFrameCount frameCount) {
    outs.clear(frameCount);
    ++renderCount_;
  }

  int renderCount_{0};
};

AURenderPullInputBlock onesPullInput = ^AUAudioUnitStatus(AudioUnitRenderActionFlags*, const AudioTimeStamp*,
                                                          AUAudioFrameCount frameCount, NSInteger,
                                                          AudioBufferList* inputData) {
  for (UInt32 channel = 0; channel < inputData->mNumberBuffers; ++channel) {
    std::fill_n(static_cast<AUValue*>(inputData->mBuffers[channel].mData), frameCount, 1.0f);
  }
  return AUAudioUnitStatus(noErr);
};

- (void)testBypassCrossfadesWhileRendering {
  SilenceEffect effect;
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
  AUAudioFrameCount frames = 512;
  effect.setRenderingFormat(1, format, frames);
  AVAudioPCMBuffer* buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:frames];
  AudioBufferList* outputData = [buffer mutableAudioBufferList];
  AudioTimeStamp timestamp = AudioTimeStamp();
  auto fadeFrames = AUAudioFrameCount(44100.0 * SilenceEffect::bypassFadeSeconds);
  auto step = 1.0f / fadeFrames;

  // Not bypassed: all output comes from the kernel.
  XCTAssertEqual(effect.processAndRender(&timestamp, frames, 0, outputData, nullptr, onesPullInput), noErr);
  XCTAssertEqual(buffer.floatChannelData[0][frames - 1], 0.0f);

  // Bypass while rendering fades from processed (0.0) to unprocessed (1.0) over `fadeFrames` with no jumps.
  effect.setBypass(true);
  XCTAssertEqual(effect.processAndRender(&timestamp, frames, 0, outputData, nullptr, onesPullInput), noErr);
  for (UInt32 channel = 0; channel < outputData->mNumberBuffers; ++channel) {
    auto ptr = buffer.floatChannelData[channel];
    XCTAssertEqualWithAccuracy(ptr[0], step, 1.0e-6);
    for (UInt32 frame = 1; frame < frames; ++frame) {
      XCTAssertGreaterThanOrEqual(ptr[frame], ptr[frame - 1]);
      XCTAssertLessThanOrEqual(ptr[frame] - ptr[frame - 1], step + 1.0e-6);
    }
    XCTAssertEqualWithAccuracy(ptr[fadeFrames - 1], 1.0f, 1.0e-4);
    XCTAssertEqual(ptr[frames - 1], 1.0f);
  }

  // Once the fade is done, the kernel is no longer called and the input passes through.
  auto renderCount = effect.renderCount_;
  XCTAssertEqual(effect.processAndRender(&timestamp, frames, 0, outputData, nullptr, onesPullInput), noErr);
  XCTAssertEqual(effect.renderCount_, renderCount);
  XCTAssertEqual(buffer.floatChannelData[0][0], 1.0f);

  // Turning bypass off fades back to the processed signal.
  effect.setBypass(false);
  XCTAssertEqual(effect.processAndRender(&timestamp, frames, 0, outputData, nullptr, onesPullInput), noErr);
  XCTAssertEqualWithAccuracy(buffer.floatChannelData[0][0], 1.0f - step, 1.0e-6);
  XCTAssertEqual(buffer.floatChannelData[0][frames - 1], 0.0f);
}

- (void)testBypassChangeMidFadeReverses {
  SilenceEffect effect;
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:1];
  AUAudioFrameCount frames = 100;
  effect.setRenderingFormat(1, format, frames);
  AVAudioPCMBuffer* buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:frames];
  AudioBufferList* outputData = [buffer mutableAudioBufferList];
  AudioTimeStamp timestamp = AudioTimeStamp();
  auto step = 1.0f / AUAudioFrameCount(44100.0 * SilenceEffect::bypassFadeSeconds);

  effect.setBypass(true);
  XCTAssertEqual(effect.processAndRender(&timestamp, frames, 0, outputData, nullptr, onesPullInput), noErr);
  auto last = buffer.floatChannelData[0][frames - 1];
  XCTAssertGreaterThan(last, 0.0f);
  XCTAssertLessThan(last, 1.0f);

  // Reversing mid-fade continues from the current mix rather than jumping.
  effect.setBypass(false);
  XCTAssertEqual(effect.processAndRender(&timestamp, frames, 0, outputData, nullptr, onesPullInput), noErr);
  XCTAssertEqualWithAccuracy(buffer.floatChannelData[0][0], last - step, 1.0e-6);
}

- (void)testBypassSetBeforeRenderingIsImmediate {
  SilenceEffect effect;
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:1];
  AUAudioFrameCount frames = 100;
  effect.setBypass(true);
  effect.setRenderingFormat(1, format, frames);
  AVAudioPCMBuffer* buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:frames];
  AudioTimeStamp timestamp = AudioTimeStamp();

  XCTAssertEqual(effect.processAndRender(&timestamp, frames, 0, [buffer mutableAudioBufferList], nullptr,
                                         onesPullInput), noErr);
  XCTAssertEqual(effect.renderCount_, 0);
  XCTAssertEqual(buffer.floatChannelData[0][0], 1.0f);
}

- (void)testProcessAndRenderBeforeSetRenderingFormat {
  MockEffect effect;
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
  AVAudioPCMBuffer* buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:512];
  AudioTimeStamp timestamp = AudioTimeStamp();

  XCTAssertFalse(effect.isRendering());
  XCTAssertEqual(effect.processAndRender(&timestamp, 512, 0, [buffer mutableAudioBufferList], nullptr, mockPullInput),
                 kAudioUnitErr_Uninitialized);
  XCTAssertTrue(effect.frameCounts_.empty());
}

- (void)testProcessAndRenderAfterDeallocateRenderResources {
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
  AVAudioPCMBuffer* buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:512];
  AudioTimeStamp timestamp = AudioTimeStamp();

  self.effect->deallocateRenderResources();
  XCTAssertEqual(self.effect->processAndRender(&timestamp, 512, 0, [buffer mutableAudioBufferList], nullptr,
                                               mockPullInput),
                 kAudioUnitErr_Uninitialized);
  XCTAssertTrue(self.effect->frameCounts_.empty());

  // Rendering works again once resources are allocated again.
  [self setRenderingFormat];
  XCTAssertEqual(self.effect->processAndRender(&timestamp, 512, 0, [buffer mutableAudioBufferList], nullptr,
                                               mockPullInput),
                 noErr);
  XCTAssertEqual(self.effect->frameCounts_.size(), 1);
}

- (void)testProcessAndRenderInvalidOutputBus {
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
  AVAudioPCMBuffer* buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:512];
  AudioTimeStamp timestamp = AudioTimeStamp();

  // Only one output bus was set up in `setUp`.
  XCTAssertEqual(self.effect->processAndRender(&timestamp, 512, 1, [buffer mutableAudioBufferList], nullptr,
                                               mockPullInput),
                 kAudioUnitErr_Uninitialized);
  XCTAssertEqual(self.effect->processAndRender(&timestamp, 512, -1, [buffer mutableAudioBufferList], nullptr,
                                               mockPullInput),
                 kAudioUnitErr_Uninitialized);
  XCTAssertTrue(self.effect->frameCounts_.empty());
}

- (void)testProcessAndRenderWithPullInput {
  [self startBypassed];
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
  AUAudioFrameCount maxFrames = 512;

  AudioTimeStamp timestamp = AudioTimeStamp();

  // Test without a pullInput routine
  AUAudioFrameCount frames = maxFrames;
  AVAudioPCMBuffer* buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:maxFrames];
  AudioBufferList *outputData = [buffer mutableAudioBufferList];
  auto status = self.effect->processAndRender(&timestamp, frames, 0, outputData, nullptr, mockPullInput);
  XCTAssertEqual(status, 0);
  XCTAssertTrue(self.effect->frameCounts_.empty());

  AudioBuffer& left = outputData->mBuffers[0];
  XCTAssertEqual(left.mNumberChannels, 1);
  XCTAssertEqual(left.mDataByteSize, maxFrames * sizeof(AUValue));
  auto ptr = static_cast<AUValue*>(left.mData);
  XCTAssertEqual(ptr[maxFrames - 1], 511.0);

  AudioBuffer& right = outputData->mBuffers[1];
  XCTAssertEqual(right.mNumberChannels, 1);
  XCTAssertEqual(right.mDataByteSize, maxFrames * sizeof(AUValue));
  ptr = static_cast<AUValue*>(right.mData);
  XCTAssertEqual(ptr[maxFrames - 1], 511.0);
}

- (void)testProcessAndRenderingInPlace {
  [self startBypassed];
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
  AUAudioFrameCount maxFrames = 512;

  AudioTimeStamp timestamp = AudioTimeStamp();

  // Test without a pullInput routine
  AUAudioFrameCount frames = maxFrames;
  AVAudioPCMBuffer* buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:maxFrames];
  AudioBufferList *outputData = [buffer mutableAudioBufferList];

  outputData->mBuffers[0].mData = nil;
  outputData->mBuffers[1].mData = nil;

  auto status = self.effect->processAndRender(&timestamp, frames, 0, outputData, nullptr, mockPullInput);
  XCTAssertEqual(status, 0);
  XCTAssertTrue(self.effect->frameCounts_.empty());

  AudioBuffer& left = outputData->mBuffers[0];
  XCTAssertEqual(left.mNumberChannels, 1);
  XCTAssertEqual(left.mDataByteSize, maxFrames * sizeof(AUValue));
  auto ptr = static_cast<AUValue*>(left.mData);
  XCTAssertEqual(ptr[maxFrames - 1], 511.0);

  AudioBuffer& right = outputData->mBuffers[1];
  XCTAssertEqual(right.mNumberChannels, 1);
  XCTAssertEqual(right.mDataByteSize, maxFrames * sizeof(AUValue));
  ptr = static_cast<AUValue*>(right.mData);
  XCTAssertEqual(ptr[maxFrames - 1], 511.0);
}

- (void)testEventRampingDuration {
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
  AUAudioFrameCount maxFrames = 512;
  AudioTimeStamp timestamp = AudioTimeStamp();
  AUAudioFrameCount frames = maxFrames;
  AVAudioPCMBuffer* buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:maxFrames];
  AudioBufferList *outputData = [buffer mutableAudioBufferList];
  outputData->mBuffers[0].mData = nil;
  outputData->mBuffers[1].mData = nil;

  // Set a parameter that ramps for 4 samples
  AUParameterEvent* rampingEvent = new AUParameterEvent();
  rampingEvent->next = nullptr;
  rampingEvent->eventSampleTime = -1;
  rampingEvent->parameterAddress = 1;
  rampingEvent->rampDurationSampleFrames = 4;
  rampingEvent->value = 10;

  AURenderEvent* eventList = reinterpret_cast<AURenderEvent*>(rampingEvent);
  eventList->head.eventType = AURenderEventParameterRamp;

  // Do rendering for 512 samples. Expectation is 4 1-sample render calls and then 1 508 sample render.
  auto status = self.effect->processAndRender(&timestamp, frames, 0, outputData, eventList, mockPullInput);
  XCTAssertEqual(status, 0);
  XCTAssertEqual(self.effect->param_.getImmediate(), 10.0);
  XCTAssertEqual(self.effect->param_.getPending(), 10.0);
  XCTAssertEqual(self.effect->frameCounts_.size(), 1);
  XCTAssertEqual(self.effect->frameCounts_[0], 512);
//  XCTAssertEqual(self.effect->frameCounts_[1], 1);
//  XCTAssertEqual(self.effect->frameCounts_[2], 1);
//  XCTAssertEqual(self.effect->frameCounts_[3], 1);
//  XCTAssertEqual(self.effect->frameCounts_[4], 508);
}

- (void)testHostRampDurationIsInFrames {
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
  AUAudioFrameCount frames = 512;
  AVAudioPCMBuffer* buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:frames];
  AudioBufferList* outputData = [buffer mutableAudioBufferList];
  outputData->mBuffers[0].mData = nil;
  outputData->mBuffers[1].mData = nil;
  AudioTimeStamp timestamp = AudioTimeStamp();

  // A host ramp of 1024 frames with 512-frame render calls must take 2 render calls, not 1024.
  AUParameterEvent event{};
  event.next = nullptr;
  event.eventSampleTime = -1;
  event.parameterAddress = 1;
  event.rampDurationSampleFrames = 1024;
  event.value = 10;
  AURenderEvent* eventList = reinterpret_cast<AURenderEvent*>(&event);
  eventList->head.eventType = AURenderEventParameterRamp;

  XCTAssertEqual(self.effect->processAndRender(&timestamp, frames, 0, outputData, eventList, mockPullInput), 0);
  XCTAssertEqual(self.effect->paramValues_.back(), 5);
  XCTAssertEqual(self.effect->rampRemaining(), 512);

  timestamp.mSampleTime += frames;
  XCTAssertEqual(self.effect->processAndRender(&timestamp, frames, 0, outputData, nullptr, mockPullInput), 0);
  XCTAssertEqual(self.effect->paramValues_.back(), 10);
  XCTAssertFalse(self.effect->param_.isRamping());
}

- (void)testZeroLengthHostRampIsImmediate {
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
  AUAudioFrameCount frames = 512;
  AVAudioPCMBuffer* buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:frames];
  AudioBufferList* outputData = [buffer mutableAudioBufferList];
  outputData->mBuffers[0].mData = nil;
  outputData->mBuffers[1].mData = nil;
  AudioTimeStamp timestamp = AudioTimeStamp();

  AUParameterEvent event{};
  event.next = nullptr;
  event.eventSampleTime = -1;
  event.parameterAddress = 1;
  event.rampDurationSampleFrames = 0;
  event.value = 10;
  AURenderEvent* eventList = reinterpret_cast<AURenderEvent*>(&event);
  eventList->head.eventType = AURenderEventParameterRamp;

  // A ramp duration of 0 means an immediate change. It must not underflow into a ~4 billion call ramp.
  XCTAssertEqual(self.effect->processAndRender(&timestamp, frames, 0, outputData, eventList, mockPullInput), 0);
  XCTAssertEqual(self.effect->paramValues_.back(), 10);
  XCTAssertEqual(self.effect->rampRemaining(), 0);
}

- (void)testFutureEventDoesNotExceedRenderBlock {
  AudioTimeStamp timestamp = AudioTimeStamp();
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
  AVAudioPCMBuffer* buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:512];
  AudioBufferList* outputData = [buffer mutableAudioBufferList];

  AUParameterEvent event{};
  event.next = nullptr;
  event.eventSampleTime = 4;
  event.parameterAddress = 1;
  event.rampDurationSampleFrames = 4;
  event.value = 10;

  AURenderEvent* eventList = reinterpret_cast<AURenderEvent*>(&event);
  eventList->head.eventType = AURenderEventParameterRamp;

  auto status = self.effect->processAndRender(&timestamp, 2, 0, outputData, eventList, mockPullInput);

  XCTAssertEqual(status, 0);
  XCTAssertEqual(self.effect->frameCounts_.size(), 1);
  XCTAssertEqual(self.effect->frameCounts_[0], 2);
  XCTAssertEqual(self.effect->param_.rampingFrameValue(), 0.0);
}

- (void)testUIRampingDuration {
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
  AUAudioFrameCount maxFrames = 512;
  AudioTimeStamp timestamp = AudioTimeStamp();
  AUAudioFrameCount frames = maxFrames;
  AVAudioPCMBuffer* buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:maxFrames];
  AudioBufferList *outputData = [buffer mutableAudioBufferList];
  outputData->mBuffers[0].mData = nil;
  outputData->mBuffers[1].mData = nil;

  self.effect->deallocateRenderResources();
  self.effect->setRenderingFormat(1, format, maxFrames, 0.015);

  // Set a parameter that ramps for 32 render cycle
  self.effect->param_.setPending(882.0);
  XCTAssertEqual(self.effect->param_.getPending(), 882.0);
  XCTAssertEqual(self.effect->param_.getImmediate(), 882.0);
  XCTAssertEqual(self.effect->param_.frameValue(), 0.0);
  XCTAssertTrue(self.effect->param_.canRamp());

  XCTAssertEqual(self.effect->rampRemaining(), 0);
  XCTAssertEqualWithAccuracy(self.effect->treeBasedRampDuration(), 0.015011, 1.0e-6);

  XCTAssertEqual(0, self.effect->processAndRender(&timestamp, 1, 0, outputData, nullptr, mockPullInput));
  XCTAssertEqual(0, self.effect->processAndRender(&timestamp, 1, 0, outputData, nullptr, mockPullInput));
  XCTAssertEqual(0, self.effect->processAndRender(&timestamp, 512, 0, outputData, nullptr, mockPullInput));

  XCTAssertEqual(self.effect->frameCounts_.size(), 3);
  XCTAssertEqual(self.effect->frameCounts_[0], 1);
  XCTAssertEqual(self.effect->frameCounts_[1], 1);
  XCTAssertEqual(self.effect->frameCounts_.back(), 512);
  XCTAssertEqual(self.effect->rampRemaining(), 148);
  XCTAssertEqual(self.effect->paramValues_.size(), 3);
  XCTAssertEqualWithAccuracy(self.effect->paramValues_[0], 1, 1.0e-6);
  XCTAssertEqualWithAccuracy(self.effect->paramValues_[1], 2, 1.0e-6);
  XCTAssertEqualWithAccuracy(self.effect->paramValues_[2], 684.0, 1.0e-6);
  self.effect->frameCounts_.clear();
}

- (void)testRampingDurationClearedOnRenderStateChange {
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
  AUAudioFrameCount maxFrames = 512;
  AudioTimeStamp timestamp = AudioTimeStamp();
  AUAudioFrameCount frames = maxFrames;
  AVAudioPCMBuffer* buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:maxFrames];
  AudioBufferList *outputData = [buffer mutableAudioBufferList];
  outputData->mBuffers[0].mData = nil;
  outputData->mBuffers[1].mData = nil;

  AUParameterEvent* rampingEvent = new AUParameterEvent();
  rampingEvent->next = nullptr;
  rampingEvent->eventSampleTime = -1;
  rampingEvent->parameterAddress = 1;
  rampingEvent->rampDurationSampleFrames = 4;
  rampingEvent->value = 10;

  AURenderEvent* eventList = reinterpret_cast<AURenderEvent*>(rampingEvent);
  eventList->head.eventType = AURenderEventParameterRamp;

  // Do 2 frames. Should be split into 2 1-frame render calls.
  auto status = self.effect->processAndRender(&timestamp, 2, 0, outputData, eventList, mockPullInput);
  XCTAssertEqual(status, 0);
  XCTAssertEqual(self.effect->frameCounts_.size(), 1);
  XCTAssertEqual(self.effect->frameCounts_[0], 2);

  // Stop / start rendering
  self.effect->deallocateRenderResources();
  [self setRenderingFormat];

  // Do 10 frames. Should be done as 1 10-frame render call.
  status = self.effect->processAndRender(&timestamp, 10, 0, outputData, nullptr, mockPullInput);
  XCTAssertEqual(status, 0);
  XCTAssertEqual(self.effect->frameCounts_.size(), 2);
  XCTAssertEqual(self.effect->frameCounts_[0], 2);
  XCTAssertEqual(self.effect->frameCounts_[1], 10);
}

- (void)testDetectParameterChange {
  self.effect->param_.setPending(123.5);
  XCTAssertEqualWithAccuracy(self.effect->param_.getPending(), 123.5, epsilon);
  XCTAssertEqual(self.effect->param_.getImmediate(), 123.5);
  XCTAssertTrue(self.effect->checkForTreeBasedParameterChanges());
  XCTAssertTrue(self.effect->rampRemaining() > 0);
}

- (void)testRenderDisableClearsRamping {
  self.effect->param_.setPending(123.5);
  self.effect->checkForTreeBasedParameterChanges();
  XCTAssertTrue(self.effect->rampRemaining() > 0);
  self.effect->deallocateRenderResources();
  XCTAssertFalse(self.effect->rampRemaining() > 0);
}

struct MockEffectWithRenderingStateChanged : public EventProcessor<MockEffectWithRenderingStateChanged>
{
  using super = EventProcessor<MockEffectWithRenderingStateChanged>;

  MockEffectWithRenderingStateChanged() : super("mock") { registerParameters({param1_, param2_}); }
  bool isRendering() const { return super::isRendering(); }
  void doRendering(BusBuffers, BusBuffers, AUAudioFrameCount frameCount) {}
  void doRenderingStateChanged(bool rendering) { ++renderingStateChanges_; }
  bool checkForTreeBasedParameterChanges() { return super::checkForParameterValueChanges(); }

  Parameters::Float param1_{0, 0.0};
  Parameters::Float param2_{1, 0.0};
  int renderingStateChanges_{0};
};

ValidatedKernel<MockEffectWithRenderingStateChanged> _mockEffectWithRenderingStateChanged;

- (void)testRenderingStateChanged {
  auto effect = new MockEffectWithRenderingStateChanged();
  XCTAssertEqual(effect->renderingStateChanges_, 0);
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
  AUAudioFrameCount maxFrames = 512;
  effect->setRenderingFormat(1, format, maxFrames);
  XCTAssertEqual(effect->renderingStateChanges_, 1);
  effect->deallocateRenderResources();
  XCTAssertEqual(effect->renderingStateChanges_, 2);
}

- (void)testRenderingStateChangeClearsRamping {
  auto effect = new MockEffectWithRenderingStateChanged();
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
  AUAudioFrameCount maxFrames = 512;
  effect->setRenderingFormat(1, format, maxFrames, 0.016);

  XCTAssertTrue(effect->isRendering());
  XCTAssertEqualWithAccuracy(effect->treeBasedRampDuration(), 0.016009, 1.0e-6);

  effect->setParameterValue(0, 123.45);
  effect->setParameterValue(1, 987);

  XCTAssertTrue(effect->checkForTreeBasedParameterChanges());
  XCTAssertTrue(effect->rampRemaining() > 0);
  XCTAssertEqualWithAccuracy(effect->param1_.rampingFrameValue(), 0.174858, 0.00001);
  XCTAssertEqualWithAccuracy(effect->param2_.rampingFrameValue(), 1.398017, 0.00001);

  effect->checkForTreeBasedParameterChanges();
  XCTAssertTrue(effect->rampRemaining() > 0);
  XCTAssertEqualWithAccuracy(effect->param1_.rampingFrameValue(), 0.349717, 0.00001);
  XCTAssertEqualWithAccuracy(effect->param2_.rampingFrameValue(), 2.796034, 0.00001);

  effect->deallocateRenderResources();
  XCTAssertFalse(effect->rampRemaining() > 0);
  XCTAssertEqualWithAccuracy(effect->param1_.rampingFrameValue(), 123.45, 0.00001);
  XCTAssertEqualWithAccuracy(effect->param1_.rampingFrameValue(), 123.45, 0.00001);
  XCTAssertEqualWithAccuracy(effect->param2_.rampingFrameValue(), 987.0, 0.00001);
}

struct MockEffectWithMIDI : public EventProcessor<MockEffectWithMIDI>
{
  using super = EventProcessor<MockEffectWithMIDI>;

  MockEffectWithMIDI() : super("mock") { registerParameter(param_); }

  void doMIDIEvent(const AUMIDIEvent&) { midiEvents_ += 1; }

  void doRendering(BusBuffers, BusBuffers, AUAudioFrameCount frameCount) {}

  Parameters::Float param_{0};
  int midiEvents_{0};
};

- (void)testMIDIEventProcessing {
  auto effect = new MockEffectWithMIDI();
  XCTAssertEqual(effect->midiEvents_, 0);
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
  AUAudioFrameCount maxFrames = 512;
  effect->setRenderingFormat(1, format, maxFrames);

  AudioTimeStamp timestamp = AudioTimeStamp();
  AUAudioFrameCount frames = maxFrames;
  AVAudioPCMBuffer* buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:maxFrames];
  AudioBufferList *outputData = [buffer mutableAudioBufferList];
  outputData->mBuffers[0].mData = nil;
  outputData->mBuffers[1].mData = nil;

  AUMIDIEvent* midiEvent = new AUMIDIEvent();
  midiEvent->next = nullptr;
  midiEvent->eventSampleTime = -1;

  AURenderEvent* eventList = reinterpret_cast<AURenderEvent*>(midiEvent);
  eventList->head.eventType = AURenderEventMIDI;

  auto status = effect->processAndRender(&timestamp, maxFrames, 0, outputData, eventList, mockPullInput);
  XCTAssertEqual(status, 0);
  XCTAssertEqual(effect->midiEvents_, 1);
}

/// Kernel that derives each output sample from its input sample, so that misaligned input buffers are detectable.
struct MockInputReadingEffect : public EventProcessor<MockInputReadingEffect>
{
  using super = EventProcessor<MockInputReadingEffect>;

  MockInputReadingEffect() : super("mock") { registerParameter(param_); }

  void doRendering(BusBuffers ins, BusBuffers outs, AUAudioFrameCount frameCount) {
    for (size_t channel = 0; channel < outs.size(); ++channel) {
      for (AUAudioFrameCount frame = 0; frame < frameCount; ++frame) {
        outs[channel][frame] = ins[channel][frame] + 1000;
      }
    }
  }

  Parameters::Float param_{1, 0.0};
};

- (void)renderWithMidBlockEvent:(BOOL)inPlace {
  MockInputReadingEffect effect;
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
  AUAudioFrameCount frames = 512;
  effect.setRenderingFormat(1, format, frames);

  AVAudioPCMBuffer* buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:frames];
  AudioBufferList* outputData = [buffer mutableAudioBufferList];
  if (inPlace) {
    outputData->mBuffers[0].mData = nil;
    outputData->mBuffers[1].mData = nil;
  }

  // An event at frame 100 splits the block into renders of 100 and 412 frames.
  AUParameterEvent event{};
  event.next = nullptr;
  event.eventSampleTime = 100;
  event.parameterAddress = 1;
  event.value = 0.5;
  AURenderEvent* eventList = reinterpret_cast<AURenderEvent*>(&event);
  eventList->head.eventType = AURenderEventParameter;

  AudioTimeStamp timestamp = AudioTimeStamp();
  XCTAssertEqual(effect.processAndRender(&timestamp, frames, 0, outputData, eventList, mockPullInput), 0);

  // `mockPullInput` writes the frame index as each input sample, so every output sample must be its index + 1000.
  // Before the input buffers were offset with the output ones, the second render read the input from frame 0.
  for (UInt32 channel = 0; channel < outputData->mNumberBuffers; ++channel) {
    auto ptr = static_cast<AUValue*>(outputData->mBuffers[channel].mData);
    XCTAssertEqual(ptr[0], 1000.0);
    XCTAssertEqual(ptr[99], 1099.0);
    XCTAssertEqual(ptr[100], 1100.0);
    XCTAssertEqual(ptr[frames - 1], 1000.0 + frames - 1);
  }
}

- (void)testInputAlignedWithOutputAfterMidBlockEvent {
  [self renderWithMidBlockEvent:NO];
}

- (void)testInPlaceInputAlignedWithOutputAfterMidBlockEvent {
  [self renderWithMidBlockEvent:YES];
}

- (void)testBypassWithoutInputEmitsSilence {
  [self startBypassed];
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
  AUAudioFrameCount frames = 512;
  AVAudioPCMBuffer* buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:frames];
  AudioBufferList* outputData = [buffer mutableAudioBufferList];

  // Stale samples from a previous render must not leak out while bypassed.
  for (UInt32 channel = 0; channel < outputData->mNumberBuffers; ++channel) {
    std::fill_n(static_cast<AUValue*>(outputData->mBuffers[channel].mData), frames, 7.0f);
  }

  // An event at frame 100 splits the block, so both segments must be cleared.
  AUParameterEvent event{};
  event.next = nullptr;
  event.eventSampleTime = 100;
  event.parameterAddress = 1;
  event.value = 0.5;
  AURenderEvent* eventList = reinterpret_cast<AURenderEvent*>(&event);
  eventList->head.eventType = AURenderEventParameter;

  AudioTimeStamp timestamp = AudioTimeStamp();
  XCTAssertEqual(self.effect->processAndRender(&timestamp, frames, 0, outputData, eventList, nullptr), 0);
  XCTAssertTrue(self.effect->frameCounts_.empty());

  for (UInt32 channel = 0; channel < outputData->mNumberBuffers; ++channel) {
    auto ptr = static_cast<AUValue*>(outputData->mBuffers[channel].mData);
    XCTAssertEqual(std::count(ptr, ptr + frames, 0.0f), frames);
  }
}

/// Kernel that records the first input channel pointer it is given for each render.
struct MockInputRecordingEffect : public EventProcessor<MockInputRecordingEffect>
{
  using super = EventProcessor<MockInputRecordingEffect>;

  MockInputRecordingEffect() : super("mock") {}

  void doRendering(BusBuffers ins, BusBuffers, AUAudioFrameCount) { inputs_.push_back(ins[0]); }

  std::vector<AUValue*> inputs_{};
};

- (void)testRenderWithoutPullInputHasNoStaleInput {
  MockInputRecordingEffect effect;
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
  AUAudioFrameCount frames = 512;
  effect.setRenderingFormat(1, format, frames);
  AVAudioPCMBuffer* buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:frames];
  AudioBufferList* outputData = [buffer mutableAudioBufferList];
  AudioTimeStamp timestamp = AudioTimeStamp();

  // The first render pulls input, so the kernel sees it.
  XCTAssertEqual(effect.processAndRender(&timestamp, frames, 0, outputData, nullptr, mockPullInput), 0);
  XCTAssertNotEqual(effect.inputs_.back(), nullptr);

  // A later render without upstream input must not hand the kernel the previous render's input buffers.
  XCTAssertEqual(effect.processAndRender(&timestamp, frames, 0, outputData, nullptr, nullptr), 0);
  XCTAssertEqual(effect.inputs_.back(), nullptr);

  // The same holds after render resources are released and allocated again.
  XCTAssertEqual(effect.processAndRender(&timestamp, frames, 0, outputData, nullptr, mockPullInput), 0);
  effect.deallocateRenderResources();
  effect.setRenderingFormat(1, format, frames);
  XCTAssertEqual(effect.processAndRender(&timestamp, frames, 0, outputData, nullptr, nullptr), 0);
  XCTAssertEqual(effect.inputs_.back(), nullptr);
}

- (void)testBypassAfterPullInputRenderEmitsSilenceWithoutInput {
  [self startBypassed];
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
  AUAudioFrameCount frames = 512;
  AVAudioPCMBuffer* buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:frames];
  AudioBufferList* outputData = [buffer mutableAudioBufferList];
  AudioTimeStamp timestamp = AudioTimeStamp();

  XCTAssertEqual(self.effect->processAndRender(&timestamp, frames, 0, outputData, nullptr, mockPullInput), 0);

  // With no upstream input on the next render, bypass must emit silence rather than pass through stale input.
  for (UInt32 channel = 0; channel < outputData->mNumberBuffers; ++channel) {
    std::fill_n(static_cast<AUValue*>(outputData->mBuffers[channel].mData), frames, 7.0f);
  }
  XCTAssertEqual(self.effect->processAndRender(&timestamp, frames, 0, outputData, nullptr, nullptr), 0);
  for (UInt32 channel = 0; channel < outputData->mNumberBuffers; ++channel) {
    auto ptr = static_cast<AUValue*>(outputData->mBuffers[channel].mData);
    XCTAssertEqual(std::count(ptr, ptr + frames, 0.0f), frames);
  }
}

- (void)renderParameterEvent:(AUValue)value frameCount:(AVAudioFrameCount)frameCount {
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
  AVAudioPCMBuffer* buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:512];
  AUParameterEvent event{};
  event.next = nullptr;
  event.eventSampleTime = -1;
  event.parameterAddress = 1;
  event.value = value;
  AURenderEvent* eventList = reinterpret_cast<AURenderEvent*>(&event);
  eventList->head.eventType = AURenderEventParameter;
  AudioTimeStamp timestamp = AudioTimeStamp();
  XCTAssertEqual(self.effect->processAndRender(&timestamp, frameCount, 0, [buffer mutableAudioBufferList], eventList,
                                               nullptr), 0);
}

- (void)testHostParameterEventIsSmoothedOverTreeBasedRampDuration {
  XCTAssertEqualWithAccuracy(self.effect->treeBasedRampDuration(), 0.016009, 1.0e-6);
  [self renderParameterEvent:16.0 frameCount: 1];
  XCTAssertEqual(self.effect->rampRemaining(), 705);
  XCTAssertEqual(self.effect->paramValues_.back(), 0);
  [self renderParameterEvent:16.0 frameCount: 1];
  XCTAssertEqual(self.effect->paramValues_.back(), 0);
  [self renderParameterEvent:16.0 frameCount: 6];
  XCTAssertEqual(self.effect->paramValues_.back(), 0);
  XCTAssertEqual(self.effect->rampRemaining(), 700);
  XCTAssertTrue(self.effect->param_.isRamping());
}

- (void)testHostParameterEventIsImmediateWithoutTreeBasedRamp {
  // A tree-based duration of 0 or 1 frames applies host parameter events immediately. At a sample rate of 1 Hz, those are
  // durations of 0 and 1 seconds.
  for (AUValue duration : {0.0, 1.0}) {
    self.effect->deallocateRenderResources();
    AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:1.0 channels:2];
    self.effect->setRenderingFormat(1, format, 512, duration);
    AUValue value = 16.0f + duration;
    XCTAssertEqual(self.effect->rampRemaining(), 0);
    [self renderParameterEvent:value frameCount:512];
    XCTAssertEqual(self.effect->param_.rampingFrameValue(), value);
    [self renderParameterEvent:value frameCount:512];
    XCTAssertEqual(self.effect->rampRemaining(), 0);
    XCTAssertFalse(self.effect->param_.isRamping());
  }
}

- (void)testInvalidBufferListReturnsStatus {
  AudioTimeStamp timestamp = AudioTimeStamp();

  // The effect is configured for stereo, so a mono buffer list is rejected instead of terminating the process.
  AVAudioFormat* mono = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:1];
  AVAudioPCMBuffer* monoBuffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:mono frameCapacity:512];
  XCTAssertEqual(self.effect->processAndRender(&timestamp, 512, 0, [monoBuffer mutableAudioBufferList], nullptr,
                                               mockPullInput),
                 kAudioUnitErr_FormatNotSupported);

  // A stereo list with storage for only one channel is rejected as well.
  AVAudioFormat* stereo = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
  AVAudioPCMBuffer* stereoBuffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:stereo frameCapacity:512];
  AudioBufferList* partial = [stereoBuffer mutableAudioBufferList];
  partial->mBuffers[1].mData = nil;
  XCTAssertEqual(self.effect->processAndRender(&timestamp, 512, 0, partial, nullptr, mockPullInput),
                 kAudio_ParamError);

  XCTAssertTrue(self.effect->frameCounts_.empty());
}

- (void)testTooManyFramesIsRejectedBeforePulling {
  // The capacity check lives here, since a buffer list does not record its capacity for `pullInput` to check.
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
  AVAudioPCMBuffer* buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:1024];
  __block bool pulled = false;
  AURenderPullInputBlock pull = ^AUAudioUnitStatus(AudioUnitRenderActionFlags*, const AudioTimeStamp*,
                                                   AUAudioFrameCount, NSInteger, AudioBufferList*) {
    pulled = true;
    return noErr;
  };
  AudioTimeStamp timestamp = AudioTimeStamp();

  // The effect was configured for at most 512 frames.
  XCTAssertEqual(self.effect->processAndRender(&timestamp, 513, 0, [buffer mutableAudioBufferList], nullptr, pull),
                 kAudioUnitErr_TooManyFramesToProcess);
  XCTAssertFalse(pulled);
  XCTAssertTrue(self.effect->frameCounts_.empty());
}

- (void)testDeallocateTwiceIsSafe {
  self.effect->deallocateRenderResources();
  self.effect->deallocateRenderResources();
  XCTAssertFalse(self.effect->isRendering());
}

- (void)testDoInterleavedRendering {
  CustomInterleaving instrument;
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
  AUAudioFrameCount frames = 512;
  instrument.setRenderingFormat(2, format, frames);
  AVAudioPCMBuffer* buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:frames];
  AudioTimeStamp timestamp{};

  // Bus 0 goes through the default implementation, which still renders through `doRendering`.
  XCTAssertEqual(instrument.processAndRender(&timestamp, frames, 0, buffer.mutableAudioBufferList, nullptr, nullptr), noErr);
  XCTAssertEqual(instrument.interleavedRenderCalls_, 1);
  XCTAssertTrue(instrument.renderedBusses_ == std::vector<NSInteger>{0});

  // A UI change is applied by the custom implementation on bus 1.
  XCTAssertTrue(instrument.setParameterValue(1, 0.5));
  XCTAssertEqual(instrument.processAndRender(&timestamp, frames, 1, buffer.mutableAudioBufferList, nullptr, nullptr), noErr);
  XCTAssertEqual(instrument.interleavedRenderCalls_, 2);
  XCTAssertTrue((instrument.renderedBusses_ == std::vector<NSInteger>{0, 1}));
  XCTAssertTrue(instrument.first_.isRamping());

  // So is a host parameter event, which the default implementation would ignore on bus 1.
  AUParameterEvent event{};
  event.eventType = AURenderEventParameterRamp;
  event.eventSampleTime = 100;
  event.parameterAddress = 1;
  event.value = 3.0;
  event.rampDurationSampleFrames = 0;
  auto eventList = reinterpret_cast<AURenderEvent*>(&event);
  XCTAssertEqual(instrument.processAndRender(&timestamp, frames, 1, buffer.mutableAudioBufferList, eventList, nullptr),
                 noErr);
  XCTAssertEqual(instrument.first_.frameValue(), 3.0);
  XCTAssertFalse(instrument.first_.isRamping());
}

- (void)testDoParameterChanged {
  XCTAssertTrue(self.effect->changedAddresses_.empty());
  self.effect->param_.setPending(99.0);
  XCTAssertTrue(self.effect->changedAddresses_.empty());
  XCTAssertTrue(self.effect->checkForTreeBasedParameterChanges());
  XCTAssertEqual(self.effect->changedAddresses_.size(), 1);
  XCTAssertEqual(self.effect->changedAddresses_[0], 1);

  // Nothing new is pending, so there is no further notification.
  XCTAssertFalse(self.effect->checkForTreeBasedParameterChanges());
  XCTAssertEqual(self.effect->changedAddresses_.size(), 1);
}

- (void)testDoParameterChangedOnlyForChangedParameters {
  MultiParameterEffect effect;
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
  effect.setRenderingFormat(1, format, 512);

  XCTAssertTrue(effect.setParameterValue(3, 5.0));
  XCTAssertTrue(effect.checkForTreeBasedParameterChanges());
  XCTAssertEqual(effect.changes_.size(), 1);
  XCTAssertEqual(effect.changes_[0].address, 3);

  // The third parameter ramps, so at notification time it still holds the old value, and the new one is the target.
  XCTAssertEqual(effect.changes_[0].frameValue, 0.0);
  XCTAssertEqual(effect.changes_[0].targetValue, 5.0);
}

- (void)testDoParameterChangedForRenderEvents {
  // A plain parameter event.
  [self renderParameterEvent:16.0 frameCount:1];
  XCTAssertEqual(self.effect->changedAddresses_.size(), 1);
  XCTAssertEqual(self.effect->changedAddresses_[0], 1);

  // A ramp event.
  AVAudioFormat* format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
  AVAudioPCMBuffer* buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:512];
  AUParameterEvent event{};
  event.eventType = AURenderEventParameterRamp;
  event.eventSampleTime = -1;
  event.parameterAddress = 1;
  event.value = 32.0;
  event.rampDurationSampleFrames = 64;
  AudioTimeStamp timestamp{};
  XCTAssertEqual(self.effect->processAndRender(&timestamp, 1, 0, buffer.mutableAudioBufferList,
                                               reinterpret_cast<AURenderEvent*>(&event), nullptr), noErr);
  XCTAssertEqual(self.effect->changedAddresses_.size(), 2);
  XCTAssertEqual(self.effect->changedAddresses_[1], 1);

  // An event for an unknown parameter is not accepted, so there is no notification.
  event.parameterAddress = 99;
  XCTAssertEqual(self.effect->processAndRender(&timestamp, 1, 0, buffer.mutableAudioBufferList,
                                               reinterpret_cast<AURenderEvent*>(&event), nullptr), noErr);
  XCTAssertEqual(self.effect->changedAddresses_.size(), 2);
}

@end
