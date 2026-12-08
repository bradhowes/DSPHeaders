// Copyright © 2022-2025 Brad Howes. All rights reserved.

#pragma once

#include "DSPHeaders/Parameters/Base.hpp"

namespace DSPHeaders::Parameters {

/**
 A pseudo-bool parameter that relies on an AUValue value to determine true or false state: only value 0.0 is `false` -- all
 other values are `true`. As such, a Bool value does not ramp which can result in audio discontinuities and "clicks". One
 solution is to cross-fade the transition so that both states are rendered at the same time and mixed together so that the
 old state is faded out and the new one is faded in.
 */
class Bool : public Base {
public:
  using super = Base;

  /**
   Construct new instance from POD value.

   @param address the AUParameterAddress for the parameter
   @param value the value to hold
   */
  explicit Bool(AUParameterAddress address, bool value = false) noexcept
  : super(address, value, false, Transformer::boolIn, Transformer::passthru) {}

  template <EnumeratedType T>
  explicit Bool(T address, bool value = false) noexcept
  : Bool(DSPHeaders::valueOf(address), value) {}

  /// @returns the boolean state of the parameter
  explicit operator bool() const noexcept { return super::getImmediate() != 0.0 ? true : false; }
};

} // end namespace DSPHeaders::Parameters
