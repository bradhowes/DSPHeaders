# ``DSPHeaders``

C++23 headers for AUv3 app extensions and digital signal processing.

## Overview

These headers were written for use in an audio unit render thread, so no memory allocations are done once rendering
starts. Although the code is all C++ or (Objective-C++), it is instrumented to support Swift C++ interoperability.

The ``DSPHeaders/EventProcessor`` template serves as the basis for AUv3 audio rendering _kernels_. It uses the
["curiously recurring template pattern" (CRTP)](https://en.wikipedia.org/wiki/Curiously_recurring_template_pattern)
instead of virtual functions: the kernel class is given as the template parameter, and C++20 concepts detect which
optional hooks the kernel provides. Only `doRendering` is mandatory.

Add `.package(url: "https://github.com/bradhowes/DSPHeaders", from: "1.1.0")` to your Swift package dependencies to
use it.

## Topics

### Rendering

- ``DSPHeaders/EventProcessor``
- ``DSPHeaders/TypeErasedKernel``
- ``DSPHeaders/BusBuffers``
- ``DSPHeaders/BusBufferFacet``
- ``DSPHeaders/BusSampleBuffer``

### Signal Processing

- ``DSPHeaders/Biquad``
- ``DSPHeaders/LowPassFilter``
- ``DSPHeaders/DelayBuffer``
- ``DSPHeaders/LFO``
- ``DSPHeaders/PhaseShifter``
- ``DSPHeaders/DSP``
- ``DSPHeaders/ConstMath``

### Parameters

This namespace contains various classes for working with runtime kernel parameters -- values that can change while the kernel
is rendering audio samples. Changes to a parameter's value come from outside the render thread, so special care is taken to
not disrupt any state that the render thread may be accessing. It is the job of the ``DSPHeaders/EventProcessor`` kernel class
to move any pending values into the render thread while kernel is not actively rendering.

- ``DSPHeaders/Parameters``
