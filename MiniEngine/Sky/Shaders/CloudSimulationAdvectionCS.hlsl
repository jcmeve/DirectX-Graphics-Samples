#include "CloudSimulationCommon.hlsli"

Texture3D<float4> CloudDisplacement : register(t15);
Texture3D<float4> Velocity : register(t6);
RWTexture3D<float4> WindowDisplacement : register(u0);
RWTexture3D<uint> ChangeMask : register(u1);
RWTexture3D<uint> OccupancyMovement : register(u2);

static const float kOccupancyDisplacementThreshold = 0.5;

static const float kDilutionDiffusion = 2.0;

struct StretchSample
{
    float Stretch;
    float NeighborDilution;
};

StretchSample GetStretch(float3 GlobalBack, float3 DisplacementCount)
{
    float3x3 J;
    float DilutionSum = 0.0;
    [unroll]
    for (uint Axis = 0; Axis < 3; ++Axis)
    {
        float3 Offset = 0.0;
        Offset[Axis] = 1.0;
        float4 Plus = CloudDisplacement.SampleLevel(LinearClampSampler, (GlobalBack + Offset) / DisplacementCount, 0);
        float4 Minus = CloudDisplacement.SampleLevel(LinearClampSampler, (GlobalBack - Offset) / DisplacementCount, 0);
        J[Axis] = Offset - (Plus.xyz - Minus.xyz) / (2.0 * kSimulationCellVoxels);
        DilutionSum += Plus.w + Minus.w;
    }
    StretchSample Ret;
    Ret.Stretch = (dot(J[0], J[0]) + dot(J[1], J[1]) + dot(J[2], J[2])) / 3.0 - 1.0;
    Ret.NeighborDilution = DilutionSum / 6.0;
    return Ret;
}


[numthreads(4, 4, 4)]
void main( uint3 DTid : SV_DispatchThreadID )
{
    uint3 DisplacementCount;
    CloudDisplacement.GetDimensions(DisplacementCount.x, DisplacementCount.y, DisplacementCount.z);
    
    float3 Pos = DTid + 0.5;
    float3 Back = TraceBack(Velocity, Pos, Velocity[DTid].xyz);
    
    float3 GlobalBack = float3(WindowOrigin / kSimulationCellVoxels) + Back;
    float4 Prev = CloudDisplacement.SampleLevel(LinearClampSampler, GlobalBack / float3(DisplacementCount), 0);
    
    float3 D = Prev.xyz + (Pos - Back) * kSimulationCellVoxels;

    float Dilution = Prev.w;
    if (EvaporationRate > 0.0)
    {
        StretchSample Strain = GetStretch(GlobalBack, float3(DisplacementCount));
        //증발 경계 스무딩
        Dilution = lerp(Dilution, Strain.NeighborDilution, 1.0 - exp(-kDilutionDiffusion * DeltaTime));
        Dilution += max(Strain.Stretch - StretchThreshold, 0.0) * EvaporationRate * DeltaTime;
    }
    Dilution += GetExpansionSource(CellToVoxel(Pos)) * DeltaTime;
    
    
    float4 New = float4(D, Dilution);
    WindowDisplacement[DTid] = New;
    
    uint3 GlobalCell = WindowOrigin / kSimulationCellVoxels + DTid;
    float3 Delta = abs(New.xyz - CloudDisplacement[GlobalCell].xyz);
    float Moved = asfloat(OccupancyMovement[GlobalCell]) + max(max(Delta.x, Delta.y), Delta.z);
    bool bChanged = Moved > kOccupancyDisplacementThreshold;
    ChangeMask[DTid] = bChanged ? 1 : 0;
    OccupancyMovement[GlobalCell] = asuint(bChanged ? 0.0 : Moved);

}