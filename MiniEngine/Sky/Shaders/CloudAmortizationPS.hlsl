#include "SkyViewCommon.hlsli"
#include "CloudCommon.hlsli"

Texture2D<float4> TransmittanceLut : register(t0);
Texture2D<float4> SkyViewLut : register(t1);
Texture3D<float4> AerialPerspectiveVolume : register(t2);
Texture2D<float> SceneDepth : register(t3);
Texture3D<float> CloudLightCache : register(t14);

struct PS_OUT
{
    float4 Color : SV_Target0;
    float Depth : SV_Target1;
};

static const float kPhaseForwardG = 0.8;
static const float kPhaseBackwardG = -0.2;
static const float kLightStepStart = 16.0; //m
static const int kLightStepCount = 6;
static const int kLightErosionStepCount = 2;
static const float2 kLightJitterPixelOffset = float2(47.0, 17.0);
static const float kGoldenRatioFrac = 0.61803398875;
static const float kMultiScatterInnerAttenuation = 0.15;

static const float kMinTransmittance = 0.01;
static const int kScatterOctaveCount = 3;
static const float kOctaveAttenuation = 0.5;
static const float kOctaveContribution = 0.5;
static const float kOctaveEccentricity = 0.5;

static const float kMinStep = 1.0;

float GetMarchJitter(uint2 Pixel, float2 PixelOffset)
{
    uint SampleIndex = FrameIndex / (kAmortizationSize * kAmortizationSize);
    return frac(InterleavedGradientNoise(Pixel + PixelOffset, 0) + SampleIndex * kGoldenRatioFrac);
}

//스텝 격자: sqrt(t) 공간 등간격 (skip 여부와 무관하게 같은 샘플 위치)
float GetNextMarchT(float t)
{
    float u = sqrt(t) + StepScale * 0.5;
    return max(u * u, t + kMinStep);
}

//skip 거리 이후의 첫 격자점
float GetSkipMarchT(float t, float SkipDistance)
{
    float StepU = StepScale * 0.5;
    float u = sqrt(t);
    float Steps = ceil((sqrt(t + SkipDistance) - u) / StepU);
    float SkipU = u + Steps * StepU;
    return max(SkipU * SkipU, t + SkipDistance);
}
float GetDualLobePhase(float CosTheta, float Eccentricity)
{
    return lerp(HenyeyGreenstein(CosTheta, kPhaseForwardG * Eccentricity),
                HenyeyGreenstein(CosTheta, kPhaseBackwardG * Eccentricity), 0.5);
}

float GetSunScattering(float LightDepth, float CosTheta)
{
    float Result = 0.0;
    float a = 1.0, b = 1.0, c = 1.0;
    for (int o = 0; o < kScatterOctaveCount; ++o)
    {
        Result += b * exp(-LightDepth * a) * GetDualLobePhase(CosTheta, c);
        a *= kOctaveAttenuation;
        b *= kOctaveContribution;
        c *= kOctaveEccentricity;
    }
    return Result;
}

float SampleLightCache(float3 RelPos)
{
    float3 Coord = (RelPos - BoundsMin) / BoundsSize;
    if (!IsInsideBounds(Coord))
        return 0.0;
    uint3 CacheSize;
    CloudLightCache.GetDimensions(CacheSize.x, CacheSize.y, CacheSize.z);
    float3 UVW = ToVolumeUVW(Coord);
    UVW.z = clamp(UVW.z, 0.5 / CacheSize.z, 1.0 - 0.5 / CacheSize.z);
    return CloudLightCache.SampleLevel(LinearWrapSampler, UVW, 0);

}
 
// 태양 방향 레이마칭
float GetLightOpticalDepth(float3 RelPos, float ViewDistance, float Jitter)
{
    float OpticalDepth = 0.0;
    float Distance = 0.0;
    float StepLength = kLightStepStart;
    for (int i = 0; i < kLightErosionStepCount; ++i)
    {
        float3 SampleRelPos = RelPos + SunDirection * (Distance + StepLength * Jitter);
        float3 Coord = (SampleRelPos - BoundsMin) / BoundsSize;

        float Density = GetVoxelCloudShadowDensity(Coord, SampleRelPos + CameraPosition, GetNoiseMipFromFootprint(StepLength));
        OpticalDepth += Density * StepLength;

        Distance += StepLength;
        StepLength *= 2.0;
    }
    return OpticalDepth * Extinction + SampleLightCache(RelPos + SunDirection * Distance);
}

float3 GetSunTransmittance(float3 RelPos)
{
    float3 SamplePosKm = CameraPositionKm + RelPos * 0.001;
    float r = length(SamplePosKm);
    float SunMu = dot(SamplePosKm / r, SunDirection);
    float PlanetShadow = (RaySphereNear(SamplePosKm, SunDirection, BottomRadius) > 0.0) ? 0.0 : 1.0;
    return SampleTransmittance(TransmittanceLut, LinearClampSampler, r, SunMu) * PlanetShadow;
}

PS_OUT main(float4 Position : SV_Position, float2 UV : TEXCOORD0)
{
    PS_OUT Ret;
    Ret.Color = 0.0;
    Ret.Depth = 0.0;
    
    //현재 이 픽셀이 원본의 어떤 곳인지 계산
    uint2 FullSize;
    SceneDepth.GetDimensions(FullSize.x, FullSize.y);
  
    uint2 Pixel = min(uint2(Position.xy) * kAmortizationSize + GetAmortizationOffset(FrameIndex), FullSize - 1);
    float2 _UV = (Pixel + 0.5)/FullSize;
    
    float3 Dir = GetWorldViewDir(_UV);
    float2 Hit = RayBoxIntersect(0.0, Dir, BoundsMin, BoundsMin + BoundsSize);

    //뎁스 버퍼로 길이 계산
    float SceneDistance = GetSceneViewDistance(_UV, SceneDepth[Pixel]) * WorldToMeters;
    Hit.y = min(Hit.y, SceneDistance);
    if (Hit.x >= Hit.y)
    {
        return Ret;
    }
 

    // 천정 방향 하늘 휘도를 환경광으로 
    float ViewHeight = length(CameraPositionKm);
    float3 SkyAmbient = SkyViewLut.SampleLevel(LinearClampSampler, SkyViewParamsToUv(false, 1.0, 1.0, ViewHeight), 0).rgb * AmbientScale;

    float CosTheta = dot(Dir, SunDirection);
    float Phase = lerp(HenyeyGreenstein(CosTheta, kPhaseForwardG), HenyeyGreenstein(CosTheta, kPhaseBackwardG), 0.5);

    float Transmittance = 1.0;
    float3 Luminance = 0.0;
    float WeightedDistance = 0.0;
    float WeightSum = 0.0;
    
    float LightJitter = GetMarchJitter(Pixel, kLightJitterPixelOffset);
    float StartU = sqrt(Hit.x) + GetMarchJitter(Pixel, 0.0) * StepScale * 0.5;
    float t = StartU * StartU;

    OccupancyGrid Grid = GetOccupancyGrid();
    
    for (uint i = 0; i < MaxSteps && t < Hit.y; ++i)
    {
        float3 RelPos = Dir * t;
        float3 Coord = (RelPos - BoundsMin) / BoundsSize;
        float NextT = GetNextMarchT(t);
        float BaseStep = NextT - t;

        float SkipDistance = GetOccupancySkipDistance(RelPos - BoundsMin, Dir, Grid);
        if (SkipDistance > 0.0)
        {
            t = GetSkipMarchT(t, SkipDistance);
            continue;
        }

        float2 CloudDensity = GetVoxelCloudDensity(Coord, RelPos + CameraPosition, t);
        float Density = CloudDensity.y;
        if (Density > 0.0)
        {
            float StepTransmittance = exp(-Density * Extinction * BaseStep);

            // Multi Scattering 근사
            float LightDepth = GetLightOpticalDepth(RelPos, t, frac(LightJitter + i * kGoldenRatioFrac));
            
            float3 InSun = SunIlluminance * GetSunTransmittance(RelPos);
            
            float CloudPhase = saturate(HenyeyGreenstein(CosTheta, 0.75) * 3.0);
            float SegmentScatter = 1.0 - exp(-Density * BaseStep);
            float3 DirectScattering = InSun * exp(-LightDepth)* CloudPhase * SegmentScatter;
            
            
            float Profile = IsInsideBounds(Coord) ? CloudDensity.x : 0.0;
            float MS_Volume = Profile;
            MS_Volume *= exp(-LightDepth * ValueRemap(CosTheta, 0.0, 0.9, 0.25, kMultiScatterInnerAttenuation /*ValueRemap(CloudDistance, -128.0, 0.0, 0.05, 0.25))*/));
            float3 MultipleScattering = InSun * MS_Volume*0.2;
            
            float3 AmbientScattering = SkyAmbient * pow(1.0 - Profile, 0.5);
            
            
            float3 StepLuminance = DirectScattering + MultipleScattering + AmbientScattering;
           
            
            float Weight = Transmittance * (1.0 - StepTransmittance);
            Luminance += StepLuminance * Weight;
            WeightedDistance += t * Weight;
            WeightSum += Weight;

            Transmittance *= StepTransmittance;
            if (Transmittance < kMinTransmittance)
                break;
        }
        t += BaseStep;
    }

    float Alpha = 1.0 - Transmittance;
    if (WeightSum > 0.0)
    {
        // Aerial Perspective 
        float4 AerialPerspective = SampleAerialPerspective(AerialPerspectiveVolume, LinearClampSampler, _UV, WeightedDistance / WeightSum * 0.001);

        //구름 끼리의 그림자 도입 시 우선 적용 해봐야함
        //AerialPerspective.rgb -= SampleAtmosphereShadow(AerialPerspectiveVolume, LinearClampSampler, _UV, WeightedDistance / WeightSum * 0.001);
        
        Luminance = Luminance * (1.0 - AerialPerspective.a) + AerialPerspective.rgb * Alpha;
    }
    Ret.Color = float4(Luminance, Alpha);
    Ret.Depth = WeightSum > 0 ? WeightedDistance / WeightSum : 0;
    
    return Ret;
}