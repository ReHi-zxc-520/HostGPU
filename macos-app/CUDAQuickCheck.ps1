if (-not [Environment]::Is64BitProcess) { throw 'This check requires 64-bit Windows PowerShell.' }
Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;

[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.System32)]

public static class HostGpuCudaCheck
{
    const string Driver = "nvcuda.dll";
    [DllImport(Driver)] static extern int cuInit(uint flags);
    [DllImport(Driver)] static extern int cuDeviceGet(out int device, int ordinal);
    [DllImport(Driver, ExactSpelling = true, CharSet = CharSet.Ansi)]
    static extern int cuDeviceGetName(StringBuilder name, int len, int device);
    [DllImport(Driver)] static extern int cuCtxCreate_v2(out IntPtr context, uint flags, int device);
    [DllImport(Driver)] static extern int cuCtxDestroy_v2(IntPtr context);
    [DllImport(Driver, ExactSpelling = true, CharSet = CharSet.Ansi)]
    static extern int cuModuleLoadData(out IntPtr module, string image);
    [DllImport(Driver)] static extern int cuModuleUnload(IntPtr module);
    [DllImport(Driver, ExactSpelling = true, CharSet = CharSet.Ansi)]
    static extern int cuModuleGetFunction(out IntPtr function, IntPtr module, string name);
    [DllImport(Driver, ExactSpelling = true, CharSet = CharSet.Ansi)]
    static extern int cuModuleGetGlobal_v2(out ulong address, out UIntPtr bytes, IntPtr module, string name);
    [DllImport(Driver)] static extern int cuLaunchKernel(IntPtr function, uint gridX, uint gridY,
        uint gridZ, uint blockX, uint blockY, uint blockZ, uint sharedBytes,
        IntPtr stream, IntPtr parameters, IntPtr extra);
    [DllImport(Driver)] static extern int cuCtxSynchronize();
    [DllImport(Driver)] static extern int cuMemcpyDtoH_v2([Out] int[] results, ulong source, UIntPtr bytes);

    const string Ptx = @".version 6.0
.target sm_50
.address_size 64
.visible .global .align 4 .u32 results[16];
.visible .entry squares()
{
    .reg .u32 index, square;
    .reg .u64 offset, address;
    mov.u32 index, %tid.x;
    mul.lo.u32 square, index, index;
    mul.wide.u32 offset, index, 4;
    mov.u64 address, results;
    add.u64 address, address, offset;
    st.global.u32 [address], square;
    ret;
}";

    static void Check(int status, string operation)
    {
        if (status != 0) throw new InvalidOperationException(operation + " returned CUDA error " + status);
    }

    public static void Run()
    {
        int device;
        Check(cuInit(0), "cuInit");
        Check(cuDeviceGet(out device, 0), "cuDeviceGet");
        var name = new StringBuilder(256);
        Check(cuDeviceGetName(name, name.Capacity, device), "cuDeviceGetName");
        Console.WriteLine("GPU: " + name);

        IntPtr context;
        Check(cuCtxCreate_v2(out context, 0, device), "cuCtxCreate");
        try
        {
            IntPtr module;
            Check(cuModuleLoadData(out module, Ptx), "cuModuleLoadData");
            try
            {
                IntPtr function;
                Check(cuModuleGetFunction(out function, module, "squares"), "cuModuleGetFunction");
                ulong address;
                UIntPtr bytes;
                Check(cuModuleGetGlobal_v2(out address, out bytes, module, "results"), "cuModuleGetGlobal");
                int[] results = new int[16];
                if (bytes.ToUInt64() != (ulong)(results.Length * sizeof(int)))
                    throw new InvalidOperationException("Unexpected GPU output buffer size.");
                Check(cuLaunchKernel(function, 1, 1, 1, 16, 1, 1, 0,
                    IntPtr.Zero, IntPtr.Zero, IntPtr.Zero), "cuLaunchKernel");
                Check(cuCtxSynchronize(), "cuCtxSynchronize");
                Check(cuMemcpyDtoH_v2(results, address, bytes), "cuMemcpyDtoH");
                for (int i = 0; i < results.Length; i++)
                    if (results[i] != i * i) throw new InvalidOperationException("Incorrect GPU result at " + i);
                Console.WriteLine("CUDA verified: " + string.Join(", ", results));
            }
            finally { cuModuleUnload(module); }
        }
        finally { cuCtxDestroy_v2(context); }
    }
}
'@
[HostGpuCudaCheck]::Run()
