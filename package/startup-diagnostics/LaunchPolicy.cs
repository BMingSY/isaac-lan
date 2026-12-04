using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

public static class IsaacLanLaunchPolicy
{
    private const uint ProcessQueryInformation = 0x0400;
    private const int ProcessImageLoadPolicy = 10;
    private const uint PreferSystem32Images = 1u << 2;

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern SafeProcessHandle OpenProcess(uint access, bool inherit, int pid);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetProcessTimes(SafeProcessHandle process, out long creation,
        out long exit, out long kernel, out long user);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetProcessMitigationPolicy(SafeProcessHandle process, int policy,
        out uint flags, UIntPtr count);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    private static extern uint QueryDosDevice(string name, StringBuilder buffer, int size);

    public static bool ReadPreferSystem32(int pid, long expectedCreation)
    {
        using (SafeProcessHandle process = OpenProcess(ProcessQueryInformation, false, pid))
        {
            if (process.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error());
            long creation, exit, kernel, user;
            if (!GetProcessTimes(process, out creation, out exit, out kernel, out user))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            if (creation != expectedCreation) throw new InvalidOperationException("PID reused");
            uint flags;
            if (!GetProcessMitigationPolicy(process, ProcessImageLoadPolicy, out flags, new UIntPtr(4)))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            return (flags & PreferSystem32Images) != 0;
        }
    }

    public static string GetVolumeDevice(string drive)
    {
        var buffer = new StringBuilder(1024);
        return QueryDosDevice(drive, buffer, buffer.Capacity) == 0 ? null : buffer.ToString();
    }
}
