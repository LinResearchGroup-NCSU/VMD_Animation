// Draws the instanced atom spheres, bond cylinders and point sprites of VMDCoordinateScene (VDW,
// CPK, Licorice, Bonds, Lines and Points on the coordinate route) through the
// VMDCoordinateInstances material. Lighting comes from VMDLighting.cginc. Back faces are culled
// (the ShaderLab default, _Cull 2), unlike the other three VMD shaders, which draw both faces.
//
// VMD_SPRITE (Points): the instance matrix holds only the atom's center and radius. The vertex
// shader places the quad's corner (-1..1 in X and Y) in view space around that center, so the quad
// faces each eye; the fragment shader drops pixels outside the unit circle and lights the rest
// with the normal of a sphere of that radius, so a disc looks like a small sphere at two
// triangles per atom. VMDCoordinateScene sets the keyword and _Cull 0 on its sprite material.
//
// VMD_LINE (Lines' bonds): an ordinary bond cylinder, widened around its axis so that it is never
// narrower on screen than _MinPixels. Sprites get the same minimum. VMD draws Lines and Points
// with a width in pixels; a fixed width in angstroms would vanish once the molecule is a little
// away, so these keep their size in angstroms up close and their pixel width further away.
Shader "VMD/CoordinateInstances"
{
    // Per-instance color; VMDCoordinateScene sets it for each batch as an array.
    Properties
    {
        _AtomColor ("Atom color", Color) = (1,1,1,1)
        [Enum(UnityEngine.Rendering.CullMode)] _Cull ("Cull", Float) = 2
        _MinPixels ("Minimum width in pixels (sprites, lines)", Float) = 0
    }
    SubShader
    {
        Tags { "RenderType"="Opaque" "Queue"="Geometry" }
        Pass
        {
            Cull [_Cull]
            CGPROGRAM
            #pragma vertex vert
            #pragma fragment frag
            #pragma target 3.5
            #pragma multi_compile_instancing
            // Both variants are always built, since the keyword is set at runtime.
            #pragma multi_compile_local __ VMD_SPRITE VMD_LINE
            // Must match the batch size of 511 instances in VMDCoordinateScene.
            #pragma instancing_options forcemaxcount:511
            #include "UnityCG.cginc"
            #include "VMDLighting.cginc"
            UNITY_INSTANCING_BUFFER_START(Atoms)
                UNITY_DEFINE_INSTANCED_PROP(float4, _AtomColor)
            UNITY_INSTANCING_BUFFER_END(Atoms)
            float _MinPixels;
            // Size in world units of one pixel at world point p, for the current eye.
            float PixelSize(float3 p)
            {
                float depth = -mul(UNITY_MATRIX_V, float4(p, 1)).z;
                return depth * 2 / (abs(UNITY_MATRIX_P[1][1]) * _ScreenParams.y);
            }
            // The instance ID selects the per-instance color. The stereo macros
            // serve Single Pass Instanced XR rendering (README, "Stereo rendering").
            struct appdata { float4 vertex : POSITION; float3 normal : NORMAL; UNITY_VERTEX_INPUT_INSTANCE_ID };
            struct v2f
            {
                float4 vertex : SV_POSITION;
                float3 normal : TEXCOORD0;
                float3 world : TEXCOORD1;
                float4 color : COLOR;
                // Sprites: the quad corner (-1..1) and the radius in world units.
                float3 sprite : TEXCOORD2;
                UNITY_VERTEX_OUTPUT_STEREO
            };
            v2f vert(appdata v)
            {
                v2f o;
                UNITY_SETUP_INSTANCE_ID(v);
                UNITY_INITIALIZE_OUTPUT(v2f, o);
                UNITY_INITIALIZE_VERTEX_OUTPUT_STEREO(o);
                o.color = UNITY_ACCESS_INSTANCED_PROP(Atoms, _AtomColor);
            #ifdef VMD_SPRITE
                float3 center = mul(unity_ObjectToWorld, float4(0, 0, 0, 1)).xyz;
                float radius = length(mul((float3x3)unity_ObjectToWorld, float3(1, 0, 0)));
                radius = max(radius, _MinPixels * 0.5 * PixelSize(center));
                float3 viewCenter = mul(UNITY_MATRIX_V, float4(center, 1)).xyz;
                o.vertex = mul(UNITY_MATRIX_P, float4(viewCenter + float3(v.vertex.xy * radius, 0), 1));
                o.world = center;
                o.sprite = float3(v.vertex.xy, radius);
            #elif defined(VMD_LINE)
                // The unit cylinder has its axis along Y: split each vertex into its point on the
                // axis and its radial offset, and stretch the offset to the minimum width.
                float3 axisPoint = mul(unity_ObjectToWorld, float4(0, v.vertex.y, 0, 1)).xyz;
                float3 radial = mul((float3x3)unity_ObjectToWorld, float3(v.vertex.x, 0, v.vertex.z));
                float radius = length(radial);
                float widen = radius > 0 ? max(1, _MinPixels * 0.5 * PixelSize(axisPoint) / radius) : 1;
                o.world = axisPoint + radial * widen;
                o.vertex = mul(UNITY_MATRIX_VP, float4(o.world, 1));
                o.normal = radius > 0 ? radial / radius : float3(0, 1, 0);
            #else
                o.vertex = UnityObjectToClipPos(v.vertex);
                o.world = mul(unity_ObjectToWorld, v.vertex).xyz;
                o.normal = UnityObjectToWorldNormal(v.normal);
            #endif
                return o;
            }
            fixed4 frag(v2f i) : SV_Target
            {
                UNITY_SETUP_STEREO_EYE_INDEX_POST_VERTEX(i);
            #ifdef VMD_SPRITE
                float r2 = dot(i.sprite.xy, i.sprite.xy);
                clip(1 - r2);
                // View space looks down -Z, so +Z points back at the eye.
                float3 normal = normalize(mul((float3x3)UNITY_MATRIX_I_V, float3(i.sprite.xy, sqrt(1 - r2))));
                return float4(VMDLighting(i.color.rgb, normal, i.world + normal * i.sprite.z), 1);
            #else
                return float4(VMDLighting(i.color.rgb, normalize(i.normal), i.world), 1);
            #endif
            }
            ENDCG
        }
    }
}
