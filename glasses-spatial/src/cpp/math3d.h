#pragma once

#include <cmath>
#include <cstring>

namespace dsw {

struct Vec3 {
    float x = 0.0f;
    float y = 0.0f;
    float z = 0.0f;
};

struct Quat {
    float x = 0.0f;
    float y = 0.0f;
    float z = 0.0f;
    float w = 1.0f;
};

struct Mat4 {
    // Column-major 4x4 matrix (OpenGL ES convention)
    float m[16] = {
        1, 0, 0, 0,
        0, 1, 0, 0,
        0, 0, 1, 0,
        0, 0, 0, 1
    };
};

inline Vec3 operator+(const Vec3& a, const Vec3& b) { return {a.x + b.x, a.y + b.y, a.z + b.z}; }
inline Vec3 operator-(const Vec3& a, const Vec3& b) { return {a.x - b.x, a.y - b.y, a.z - b.z}; }
inline Vec3 operator*(const Vec3& a, float s) { return {a.x * s, a.y * s, a.z * s}; }

inline float dot(const Vec3& a, const Vec3& b) {
    return a.x * b.x + a.y * b.y + a.z * b.z;
}

inline Vec3 cross(const Vec3& a, const Vec3& b) {
    return {
        a.y * b.z - a.z * b.y,
        a.z * b.x - a.x * b.z,
        a.x * b.y - a.y * b.x
    };
}

inline float length(const Vec3& v) {
    return std::sqrt(dot(v, v));
}

inline Vec3 normalize(const Vec3& v) {
    float len = length(v);
    if (len < 1e-6f) return {0.0f, 0.0f, -1.0f};
    return v * (1.0f / len);
}

inline Vec3 rotateByQuat(const Quat& q, const Vec3& v) {
    Vec3 u{q.x, q.y, q.z};
    float s = q.w;
    return u * (2.0f * dot(u, v))
         + v * (s * s - dot(u, u))
         + cross(u, v) * (2.0f * s);
}

inline Quat quatFromYawPitchRoll(float yawRad, float pitchRad, float rollRad) {
    float hy = yawRad * 0.5f;
    float hp = pitchRad * 0.5f;
    float hr = rollRad * 0.5f;
    float cy = std::cos(hy), sy = std::sin(hy);
    float cp = std::cos(hp), sp = std::sin(hp);
    float cr = std::cos(hr), sr = std::sin(hr);
    // q = qYaw * qPitch * qRoll (intrinsic Z roll -> local X pitch -> world Y yaw)
    Quat qYP{
        cy * sp,
        sy * cp,
        -sy * sp,
        cy * cp
    };
    Quat qR{0.0f, 0.0f, sr, cr};
    return {
        qYP.w * qR.x + qYP.x * qR.w + qYP.y * qR.z - qYP.z * qR.y,
        qYP.w * qR.y - qYP.x * qR.z + qYP.y * qR.w + qYP.z * qR.x,
        qYP.w * qR.z + qYP.x * qR.y - qYP.y * qR.x + qYP.z * qR.w,
        qYP.w * qR.w - qYP.x * qR.x - qYP.y * qR.y - qYP.z * qR.z
    };
}

inline Quat quatFromYawPitch(float yawRad, float pitchRad) {
    return quatFromYawPitchRoll(yawRad, pitchRad, 0.0f);
}

inline Quat quatFromAxisY(float angleRad) {
    float h = angleRad * 0.5f;
    return {0.0f, std::sin(h), 0.0f, std::cos(h)};
}

inline Quat quatMultiply(const Quat& a, const Quat& b) {
    return {
        a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
        a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
        a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w,
        a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z
    };
}

inline float wrapAnglePi(float a) {
    constexpr float kPi = 3.14159265358979323846f;
    constexpr float kTwoPi = 6.28318530717958647692f;
    while (a > kPi) a -= kTwoPi;
    while (a < -kPi) a += kTwoPi;
    return a;
}

inline Mat4 mat4Multiply(const Mat4& a, const Mat4& b) {
    Mat4 out;
    for (int col = 0; col < 4; ++col) {
        for (int row = 0; row < 4; ++row) {
            float sum = 0.0f;
            for (int k = 0; k < 4; ++k) {
                sum += a.m[k * 4 + row] * b.m[col * 4 + k];
            }
            out.m[col * 4 + row] = sum;
        }
    }
    return out;
}

inline Mat4 mat4FromTranslationRotationScale(const Vec3& pos, const Quat& q, const Vec3& scale) {
    float xx = q.x * q.x, yy = q.y * q.y, zz = q.z * q.z;
    float xy = q.x * q.y, xz = q.x * q.z, yz = q.y * q.z;
    float wx = q.w * q.x, wy = q.w * q.y, wz = q.w * q.z;

    Mat4 out;
    out.m[0]  = (1.0f - 2.0f * (yy + zz)) * scale.x;
    out.m[1]  = (2.0f * (xy + wz)) * scale.x;
    out.m[2]  = (2.0f * (xz - wy)) * scale.x;
    out.m[3]  = 0.0f;

    out.m[4]  = (2.0f * (xy - wz)) * scale.y;
    out.m[5]  = (1.0f - 2.0f * (xx + zz)) * scale.y;
    out.m[6]  = (2.0f * (yz + wx)) * scale.y;
    out.m[7]  = 0.0f;

    out.m[8]  = (2.0f * (xz + wy)) * scale.z;
    out.m[9]  = (2.0f * (yz - wx)) * scale.z;
    out.m[10] = (1.0f - 2.0f * (xx + yy)) * scale.z;
    out.m[11] = 0.0f;

    out.m[12] = pos.x;
    out.m[13] = pos.y;
    out.m[14] = pos.z;
    out.m[15] = 1.0f;
    return out;
}

inline Mat4 mat4InverseRigid(const Vec3& pos, const Quat& q) {
    // Transpose rotation and apply to -pos
    float xx = q.x * q.x, yy = q.y * q.y, zz = q.z * q.z;
    float xy = q.x * q.y, xz = q.x * q.z, yz = q.y * q.z;
    float wx = q.w * q.x, wy = q.w * q.y, wz = q.w * q.z;

    float r00 = 1.0f - 2.0f * (yy + zz);
    float r01 = 2.0f * (xy - wz);
    float r02 = 2.0f * (xz + wy);

    float r10 = 2.0f * (xy + wz);
    float r11 = 1.0f - 2.0f * (xx + zz);
    float r12 = 2.0f * (yz - wx);

    float r20 = 2.0f * (xz - wy);
    float r21 = 2.0f * (yz + wx);
    float r22 = 1.0f - 2.0f * (xx + yy);

    Mat4 out;
    // Column 0 = row 0 of R (transpose)
    out.m[0] = r00; out.m[1] = r01; out.m[2] = r02; out.m[3] = 0.0f;
    out.m[4] = r10; out.m[5] = r11; out.m[6] = r12; out.m[7] = 0.0f;
    out.m[8] = r20; out.m[9] = r21; out.m[10] = r22; out.m[11] = 0.0f;
    out.m[12] = -(r00 * pos.x + r10 * pos.y + r20 * pos.z);
    out.m[13] = -(r01 * pos.x + r11 * pos.y + r21 * pos.z);
    out.m[14] = -(r02 * pos.x + r12 * pos.y + r22 * pos.z);
    out.m[15] = 1.0f;
    return out;
}

inline Mat4 mat4ProjectionFromFov(
    float angleLeft,
    float angleRight,
    float angleUp,
    float angleDown,
    float nearZ,
    float farZ
) {
    float tanL = std::tan(angleLeft);
    float tanR = std::tan(angleRight);
    float tanU = std::tan(angleUp);
    float tanD = std::tan(angleDown);

    float tanW = tanR - tanL;
    float tanH = tanU - tanD;

    Mat4 out;
    std::memset(out.m, 0, sizeof(out.m));
    out.m[0]  = 2.0f / tanW;
    out.m[5]  = 2.0f / tanH;
    out.m[8]  = (tanR + tanL) / tanW;
    out.m[9]  = (tanU + tanD) / tanH;
    out.m[10] = -(farZ + nearZ) / (farZ - nearZ);
    out.m[11] = -1.0f;
    out.m[14] = -(2.0f * farZ * nearZ) / (farZ - nearZ);
    return out;
}

} // namespace dsw
