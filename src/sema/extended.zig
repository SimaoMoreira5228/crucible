const std = @import("std");

const Managed = std.math.big.int.Managed;

// NOTE: the x87 extended format, computed with integers alone so that constants do not depend on the host.
// Every result is rounded to nearest, ties to even.

const Format = struct {
    precision: u7,
    bias: i32,
};

const extended_format = Format{ .precision = 64, .bias = 16383 };
const double_format = Format{ .precision = 53, .bias = 1023 };
const single_format = Format{ .precision = 24, .bias = 127 };

// NOTE: a rounded value of one format: the mantissa holds its integer bit.
const Encoded = struct {
    exponent: u32,
    mantissa: u64,
};

// NOTE: `mantissa * 2^scale`, and a little more when `sticky`, which needs `mantissa` to be wider than the format.
fn round(format: Format, mantissa: u128, scale: i32, sticky: bool) Encoded {
    const infinity = Encoded{
        .exponent = @intCast(2 * format.bias + 1),
        .mantissa = @as(u64, 1) << @intCast(format.precision - 1),
    };
    if (mantissa == 0) return .{ .exponent = 0, .mantissa = 0 };

    const precision: i32 = format.precision;
    const length: i32 = 128 - @as(i32, @clz(mantissa));
    var unit = @max(scale + length - precision, 1 - format.bias - (precision - 1));
    const shift = unit - scale;

    var kept: u128 = 0;
    if (shift <= 0) {
        kept = mantissa << @intCast(-shift);
    } else if (shift <= 128) {
        const guard = @as(u128, 1) << @intCast(shift - 1);
        const rest = mantissa & (guard - 1);
        kept = if (shift == 128) 0 else mantissa >> @intCast(shift);
        if (mantissa & guard != 0 and (sticky or rest != 0 or kept & 1 != 0)) kept += 1;
    }

    if (kept >> @intCast(precision) != 0) {
        kept >>= 1;
        unit += 1;
    }
    if (kept >> @intCast(precision - 1) == 0) return .{ .exponent = 0, .mantissa = @intCast(kept) };

    const biased = unit + precision - 1 + format.bias;
    if (biased > 2 * format.bias) return infinity;
    return .{ .exponent = @intCast(biased), .mantissa = @intCast(kept) };
}

pub const Extended = struct {
    negative: bool = false,
    exponent: u15 = 0,
    mantissa: u64 = 0,

    const special = std.math.maxInt(u15);
    const integer_bit = @as(u64, 1) << 63;
    const quiet_bit = @as(u64, 1) << 62;

    pub const zero = Extended{};
    pub const infinity = Extended{ .exponent = special, .mantissa = integer_bit };
    pub const nan = Extended{ .exponent = special, .mantissa = integer_bit | quiet_bit };

    pub fn isNan(self: Extended) bool {
        return self.exponent == special and self.mantissa != integer_bit;
    }

    pub fn isInfinite(self: Extended) bool {
        return self.exponent == special and self.mantissa == integer_bit;
    }

    pub fn isZero(self: Extended) bool {
        return self.exponent == 0 and self.mantissa == 0;
    }

    pub fn negate(self: Extended) Extended {
        var result = self;
        result.negative = !self.negative;
        return result;
    }

    // NOTE: the ten bytes of the object representation, least significant first.
    pub fn bytes(self: Extended) [10]u8 {
        var result: [10]u8 = undefined;
        std.mem.writeInt(u64, result[0..8], self.mantissa, .little);
        const high = @as(u16, self.exponent) | (@as(u16, @intFromBool(self.negative)) << 15);
        std.mem.writeInt(u16, result[8..10], high, .little);
        return result;
    }

    // NOTE: the power of two the lowest bit of the mantissa stands for.
    fn scale(self: Extended) i32 {
        return @max(@as(i32, self.exponent), 1) - extended_format.bias - 63;
    }

    fn make(negative: bool, mantissa: u128, power: i32, sticky: bool) Extended {
        const found = round(extended_format, mantissa, power, sticky);
        return .{ .negative = negative, .exponent = @intCast(found.exponent), .mantissa = found.mantissa };
    }

    fn signed(self: Extended, negative: bool) Extended {
        var result = self;
        result.negative = negative;
        return result;
    }

    pub fn fromInt(value: u128, negative: bool) Extended {
        return make(negative, value, 0, false);
    }

    pub fn fromSigned(value: i128) Extended {
        return fromInt(@abs(value), value < 0);
    }

    // NOTE: toward zero, and null when the magnitude does not fit 128 bits.
    pub fn magnitude(self: Extended) ?u128 {
        if (self.exponent == special) return null;
        const power = self.scale();
        if (power > 0) {
            if (self.mantissa == 0) return 0;
            if (power > 64) return null;
            const shifted = @as(u128, self.mantissa) << @intCast(power);
            return if (shifted >> @intCast(power) == self.mantissa) shifted else null;
        }
        if (power <= -64) return 0;
        return self.mantissa >> @intCast(-power);
    }

    fn widen(comptime Bits: type, comptime format: Format, value: Bits) Extended {
        const fraction_width = format.precision - 1;
        const fraction: u64 = @intCast(value & ((@as(Bits, 1) << fraction_width) - 1));
        const exponent: i32 = @intCast((value >> fraction_width) & @as(Bits, @intCast(2 * format.bias + 1)));
        const negative = value >> (@bitSizeOf(Bits) - 1) != 0;

        if (exponent == 2 * format.bias + 1) {
            if (fraction == 0) return infinity.signed(negative);
            const payload = fraction << @intCast(63 - fraction_width);
            return .{ .negative = negative, .exponent = special, .mantissa = integer_bit | quiet_bit | payload };
        }
        const hidden: u64 = if (exponent == 0) 0 else @as(u64, 1) << fraction_width;
        const power = @max(exponent, 1) - format.bias - @as(i32, fraction_width);
        return make(negative, fraction | hidden, power, false);
    }

    fn narrow(self: Extended, comptime Bits: type, comptime format: Format) Bits {
        const fraction_width = format.precision - 1;
        const sign = @as(Bits, @intFromBool(self.negative)) << (@bitSizeOf(Bits) - 1);
        const all: Bits = @intCast(2 * format.bias + 1);
        const fraction_mask = (@as(Bits, 1) << fraction_width) - 1;

        if (self.exponent == special) {
            if (self.isInfinite()) return sign | (all << fraction_width);
            const payload: Bits = @truncate(self.mantissa >> @intCast(63 - fraction_width));
            return sign | (all << fraction_width) | (@as(Bits, 1) << (fraction_width - 1)) | (payload & fraction_mask);
        }
        const found = round(format, self.mantissa, self.scale(), false);
        const fraction: Bits = @as(Bits, @truncate(found.mantissa)) & fraction_mask;
        return sign | (@as(Bits, @intCast(found.exponent)) << fraction_width) | fraction;
    }

    pub fn fromDouble(value: f64) Extended {
        return widen(u64, double_format, @bitCast(value));
    }

    pub fn toDouble(self: Extended) f64 {
        return @bitCast(self.narrow(u64, double_format));
    }

    pub fn toSingle(self: Extended) f32 {
        return @bitCast(self.narrow(u32, single_format));
    }

    pub fn add(a: Extended, b: Extended) Extended {
        if (a.isNan()) return a;
        if (b.isNan()) return b;
        if (a.isInfinite()) return if (b.isInfinite() and a.negative != b.negative) nan else a;
        if (b.isInfinite()) return b;

        var high = a;
        var low = b;
        if (b.scale() > a.scale() or (b.scale() == a.scale() and b.mantissa > a.mantissa)) {
            high = b;
            low = a;
        }

        const guard = 62;
        const distance = high.scale() - low.scale();
        const larger = @as(u128, high.mantissa) << guard;
        var smaller = @as(u128, low.mantissa) << guard;
        var sticky = false;
        if (distance >= 127) {
            sticky = smaller != 0;
            smaller = 0;
        } else {
            sticky = smaller & ((@as(u128, 1) << @intCast(distance)) - 1) != 0;
            smaller >>= @intCast(distance);
        }

        const subtracting = a.negative != b.negative;
        var sum = larger + smaller;
        if (subtracting) sum = larger - smaller - @intFromBool(sticky);
        // NOTE: an exact zero is positive unless both operands are negative.
        if (sum == 0 and !sticky) return zero.signed(a.negative and b.negative);
        return make(high.negative, sum, high.scale() - guard, sticky);
    }

    pub fn subtract(a: Extended, b: Extended) Extended {
        return add(a, if (b.isNan()) b else b.negate());
    }

    pub fn multiply(a: Extended, b: Extended) Extended {
        if (a.isNan()) return a;
        if (b.isNan()) return b;

        const negative = a.negative != b.negative;
        if (a.isInfinite() or b.isInfinite()) {
            return if (a.isZero() or b.isZero()) nan else infinity.signed(negative);
        }
        const product = @as(u128, a.mantissa) * @as(u128, b.mantissa);
        return make(negative, product, a.scale() + b.scale(), false);
    }

    pub fn divide(a: Extended, b: Extended) Extended {
        if (a.isNan()) return a;
        if (b.isNan()) return b;

        const negative = a.negative != b.negative;
        if (a.isInfinite()) return if (b.isInfinite()) nan else infinity.signed(negative);
        if (b.isInfinite()) return zero.signed(negative);
        if (b.isZero()) return if (a.isZero()) nan else infinity.signed(negative);
        if (a.isZero()) return zero.signed(negative);

        const left: u7 = @intCast(@clz(a.mantissa));
        const right: u7 = @intCast(@clz(b.mantissa));
        const numerator = @as(u192, a.mantissa << @intCast(left)) << 66;
        const denominator: u192 = b.mantissa << @intCast(right);

        const quotient: u128 = @intCast(numerator / denominator);
        const power = a.scale() - left - (b.scale() - right) - 66;
        return make(negative, quotient, power, numerator % denominator != 0);
    }

    // NOTE: null when either is a NaN.
    pub fn order(a: Extended, b: Extended) ?std.math.Order {
        if (a.isNan() or b.isNan()) return null;
        if (a.isZero() and b.isZero()) return .eq;
        if (a.negative != b.negative) return if (a.negative) .lt else .gt;

        var found = std.math.order(a.exponent, b.exponent);
        if (found == .eq) found = std.math.order(a.mantissa, b.mantissa);
        return if (a.negative) found.invert() else found;
    }
};

const ParseError = error{ InvalidCharacter, OutOfMemory };

// NOTE: past these decimal exponents every value is infinite or zero.
const decimal_limit = 6000;

fn exponentOf(text: []const u8) ParseError!i64 {
    var rest = text;
    var negative = false;
    if (rest.len > 0 and (rest[0] == '+' or rest[0] == '-')) {
        negative = rest[0] == '-';
        rest = rest[1..];
    }
    if (rest.len == 0) return error.InvalidCharacter;

    var value: i64 = 0;
    for (rest) |byte| {
        const digit = std.fmt.charToDigit(byte, 10) catch return error.InvalidCharacter;
        value = @min(value * 10 + digit, 1 << 40);
    }
    return if (negative) -value else value;
}

// NOTE: a C floating constant without its suffix, decimal or hexadecimal.
pub fn parse(gpa: std.mem.Allocator, text: []const u8) ParseError!Extended {
    const hexadecimal = std.ascii.startsWithIgnoreCase(text, "0x");
    const base: u8 = if (hexadecimal) 16 else 10;
    const marker: u8 = if (hexadecimal) 'p' else 'e';
    const body = if (hexadecimal) text[2..] else text;

    var digits: std.ArrayList(u8) = .empty;
    defer digits.deinit(gpa);
    var fraction: i64 = 0;
    var point = false;
    var any = false;
    var at: usize = 0;
    while (at < body.len and std.ascii.toLower(body[at]) != marker) : (at += 1) {
        if (body[at] == '.' and !point) {
            point = true;
            continue;
        }
        _ = std.fmt.charToDigit(body[at], base) catch return error.InvalidCharacter;
        any = true;
        if (point) fraction += 1;
        if (digits.items.len > 0 or body[at] != '0') try digits.append(gpa, body[at]);
    }
    if (!any) return error.InvalidCharacter;

    var exponent: i64 = 0;
    if (at < body.len) {
        exponent = try exponentOf(body[at + 1 ..]);
    } else if (hexadecimal) {
        return error.InvalidCharacter;
    }
    if (digits.items.len == 0) return .zero;

    const count: i64 = @intCast(digits.items.len);
    const power = exponent - fraction * @as(i64, if (hexadecimal) 4 else 1);
    const reach = power + count * @as(i64, if (hexadecimal) 4 else 1);
    const limit: i64 = if (hexadecimal) 4 * decimal_limit else decimal_limit;
    if (reach > limit) return .infinity;
    if (reach < -limit) return .zero;

    return convert(gpa, digits.items, base, power) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidCharacter,
    };
}

// NOTE: `digits` in `base`, times two or ten to the `power`, as the base is hexadecimal or decimal.
fn convert(gpa: std.mem.Allocator, digits: []const u8, base: u8, power: i64) !Extended {
    var numerator = try Managed.init(gpa);
    defer numerator.deinit();
    try numerator.setString(base, digits);

    var denominator = try Managed.initSet(gpa, 1);
    defer denominator.deinit();
    var scale: i64 = 0;
    if (base == 16) {
        scale = power;
    } else {
        var ten = try Managed.initSet(gpa, 10);
        defer ten.deinit();
        var factor = try Managed.init(gpa);
        defer factor.deinit();
        try factor.pow(&ten, @intCast(@abs(power)));
        if (power >= 0) {
            var product = try Managed.init(gpa);
            defer product.deinit();
            try product.mul(&numerator, &factor);
            numerator.swap(&product);
        } else {
            denominator.swap(&factor);
        }
    }

    // NOTE: shifted so that the quotient has 70 or 71 bits, more than the format keeps.
    const shift = 70 + @as(i64, @intCast(denominator.bitCountAbs())) - @as(i64, @intCast(numerator.bitCountAbs()));
    var shifted = try Managed.init(gpa);
    defer shifted.deinit();
    var lost = false;
    if (shift >= 0) {
        try shifted.shiftLeft(&numerator, @intCast(shift));
        numerator.swap(&shifted);
    } else {
        try shifted.shiftLeft(&denominator, @intCast(-shift));
        denominator.swap(&shifted);
    }

    var quotient = try Managed.init(gpa);
    defer quotient.deinit();
    var remainder = try Managed.init(gpa);
    defer remainder.deinit();
    try quotient.divTrunc(&remainder, &numerator, &denominator);
    lost = !remainder.eqlZero();

    const mantissa = try quotient.toInt(u128);
    return Extended.make(false, mantissa, @intCast(scale - shift), lost);
}
