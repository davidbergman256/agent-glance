// Adapted from LiquidGlassEffects (https://github.com/HoYeonPark1221/LiquidGlassEffects),
// GlassVariantBridge.swift, cut down to the one setter this app uses.
//
// MIT License
//
// Copyright (c) 2026 HoYeonPark1221
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

import AgentGlanceCore
import AppKit
import ObjectiveC

/// The Liquid Glass presets macOS ships beyond `.regular` and `.clear`. `NSGlassEffectView`
/// keeps them behind a private `_variant` property; the numbers are its case order.
enum GlassVariant: Int {
    /// Glossy, strongly refracting, with a bright rim. The one preset that keeps that look in
    /// a window that isn't active; the others turn flat and frosted there.
    case bubbles = 11
}

/// Sets the private `_variant` of an `NSGlassEffectView` through the Objective-C runtime.
///
/// Nothing is linked at compile time. If the selector disappears or changes type in a future
/// macOS, the call does nothing and the glass stays at the system default. Calling an IMP with
/// the wrong signature crashes, so the selector's type encoding is checked before the call.
/// Off macOS 26 (the version it was tested on) or with `plainGlass` set, it isn't attempted at
/// all and the glass is the public `NSGlassEffectView` default (see `PrivateAPIPolicy`).
@MainActor
enum GlassVariantBridge {
    private typealias IntegerSetter = @convention(c) (AnyObject, Selector, Int) -> Void

    /// `true` when a matching setter was found and called.
    @discardableResult
    static func apply(_ variant: GlassVariant, to object: AnyObject) -> Bool {
        guard PrivateAPIPolicy.allowedHere else { return false }
        let cls: AnyClass = object_getClass(object) ?? type(of: object)
        for name in ["set_variant:", "setVariant:"] {
            let selector = NSSelectorFromString(name)
            guard let method = class_getInstanceMethod(cls, selector),
                  method_getNumberOfArguments(method) == 3,
                  encoding(method_copyReturnType(method)) == "v",
                  let argument = method_copyArgumentType(method, 2).map(encoding),
                  argument == "q" || argument == "Q"  // NSInteger only: never a narrower register
            else { continue }
            unsafeBitCast(method_getImplementation(method), to: IntegerSetter.self)(object, selector, variant.rawValue)
            return true
        }
        return false
    }

    private static func encoding(_ type: UnsafeMutablePointer<CChar>) -> String {
        defer { free(type) }
        return String(cString: type)
    }
}
