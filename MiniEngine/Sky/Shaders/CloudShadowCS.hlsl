#include "CloudCommon.hlsli"
#include "CloudShadowCommon.hlsli"

RWTexture2D<float4> CloudShadowMap : register(u0);
Texture3D<float> CloudLightCache : register(t14);

static const float kShadowStepMeters = 16.0;
static const uint kShadowMaxSteps = 256;
static const uint kShadowSearchSteps = 10;
static const float kShadowDepthEpsilon = 0.01;
static const float kShadowExitBias = 1.0;

float GetRayLightDepth(float3 RayOrigin, float3 RayDir, float3 BoxMin, float t)
{
    return SampleLightCacheVolume(CloudLightCache, (RayOrigin + RayDir * t - BoxMin) / BoundsSize);
}

float FindLightDepthT(float3 RayOrigin, float3 RayDir, float3 BoxMin, float2 Range, float Threshold)
{
    for (uint i = 0; i < kShadowSearchSteps; ++i)
    {
        float Mid = (Range.x + Range.y) * 0.5;
        if (GetRayLightDepth(RayOrigin, RayDir, BoxMin, Mid) >= Threshold)
            Range.y = Mid;
        else
            Range.x = Mid;
    }
    return Range.y;
}


[numthreads(8, 8, 1)]
void main(uint3 DTid : SV_DispatchThreadID)
{
    uint2 Size;
    CloudShadowMap.GetDimensions(Size.x, Size.y);
    if (any(DTid.xy >= Size))
        return;

    // UV->WorldPosition
    float2 UV = (DTid.xy + 0.5) / Size;
    float3 RayOrigin = mul(CloudShadowShadowToWorld, float4(UV, 0.0, 1.0)).xyz;
    float3 RayDir = -CloudShadowSunDirection;

    float3 BoxMin = BoundsMin + CameraPosition;
    float2 Hit = RayBoxIntersect(RayOrigin, RayDir, BoxMin, BoxMin + BoundsSize);

    float OpticalDepth = 0.0;
    float FrontDepth = max(Hit.y, 0.0);
    float BackDepth = FrontDepth;
    
    if (Hit.x + kShadowExitBias < Hit.y)
    {
        float2 Range = float2(Hit.x, Hit.y - kShadowExitBias);
        float TotalDepth = GetRayLightDepth(RayOrigin, RayDir, BoxMin, Range.y);
        if (TotalDepth > kShadowDepthEpsilon)
        {
            OpticalDepth = TotalDepth;
            FrontDepth = FindLightDepthT(RayOrigin, RayDir, BoxMin, Range, kShadowDepthEpsilon);
            BackDepth = FindLightDepthT(RayOrigin, RayDir, BoxMin, float2(FrontDepth, Range.y), TotalDepth - kShadowDepthEpsilon);
        }
    }

    // 평균 소멸계수 = 광학 깊이 / 두께
    float MeanExtinction = (OpticalDepth > 0.0) ? OpticalDepth / max(BackDepth - FrontDepth, kShadowStepMeters) : 0.0;
    CloudShadowMap[DTid.xy] = float4(FrontDepth, MeanExtinction, OpticalDepth, 0.0);
}