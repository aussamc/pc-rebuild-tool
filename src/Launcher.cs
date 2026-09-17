// Thin host that turns Reinstall.ps1 + catalog.csv into a single double-clickable exe.
//
// Compiled by the csc.exe that ships with the .NET Framework in every Windows install, so building
// needs no extra tooling. That compiler only understands C# 5: no string interpolation, no ?.,
// no expression-bodied members.

using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Text;

namespace PcRebuild
{
    internal static class Launcher
    {
        private static readonly string[] EmbeddedFiles = { "Reinstall.ps1", "catalog.csv" };

        private static int Main(string[] args)
        {
            string workDir = Path.Combine(Path.GetTempPath(), "pc-rebuild-" + Guid.NewGuid().ToString("N"));

            try
            {
                Directory.CreateDirectory(workDir);
                Assembly assembly = Assembly.GetExecutingAssembly();

                foreach (string name in EmbeddedFiles)
                {
                    using (Stream source = assembly.GetManifestResourceStream(name))
                    {
                        if (source == null)
                        {
                            return Fail("This build is missing its embedded " + name + ".", 10);
                        }
                        using (FileStream target = File.Create(Path.Combine(workDir, name)))
                        {
                            source.CopyTo(target);
                        }
                    }
                }

                ProcessStartInfo start = new ProcessStartInfo();
                start.FileName = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
                start.Arguments = "-NoProfile -ExecutionPolicy Bypass -File "
                    + Quote(Path.Combine(workDir, "Reinstall.ps1"))
                    + JoinArguments(args);
                start.UseShellExecute = false;

                // Lets the script prefer a catalog.csv sitting next to the exe over the bundled one.
                start.EnvironmentVariables["PCREBUILD_EXEDIR"] = Path.GetDirectoryName(assembly.Location);

                // The build stamps the release version here; the script shows it in its window.
                AssemblyInformationalVersionAttribute version = (AssemblyInformationalVersionAttribute)Attribute.GetCustomAttribute(
                    assembly, typeof(AssemblyInformationalVersionAttribute));
                if (version != null)
                {
                    start.EnvironmentVariables["PCREBUILD_VERSION"] = version.InformationalVersion;
                }

                using (Process powershell = Process.Start(start))
                {
                    powershell.WaitForExit();
                    return powershell.ExitCode;
                }
            }
            catch (Exception ex)
            {
                return Fail("Could not start the reinstall tool: " + ex.Message, 11);
            }
            finally
            {
                try
                {
                    if (Directory.Exists(workDir))
                    {
                        Directory.Delete(workDir, true);
                    }
                }
                catch (IOException)
                {
                    // A file still held open is left for Windows temp cleanup; not worth failing over.
                }
                catch (UnauthorizedAccessException)
                {
                }
            }
        }

        private static int Fail(string message, int exitCode)
        {
            Console.Error.WriteLine(message);
            Console.Error.WriteLine("Press Enter to close.");
            Console.ReadLine();
            return exitCode;
        }

        private static string JoinArguments(string[] args)
        {
            StringBuilder builder = new StringBuilder();
            foreach (string arg in args)
            {
                builder.Append(' ').Append(Quote(arg));
            }
            return builder.ToString();
        }

        // Quotes one argument using the Windows command-line rules, where backslashes are only
        // special when they precede a double quote.
        private static string Quote(string arg)
        {
            if (arg.Length > 0 && arg.IndexOfAny(new[] { ' ', '\t', '"' }) < 0)
            {
                return arg;
            }

            StringBuilder builder = new StringBuilder("\"");
            int backslashes = 0;
            foreach (char c in arg)
            {
                if (c == '\\')
                {
                    backslashes++;
                    continue;
                }
                if (c == '"')
                {
                    builder.Append('\\', backslashes * 2 + 1).Append('"');
                }
                else
                {
                    builder.Append('\\', backslashes).Append(c);
                }
                backslashes = 0;
            }
            builder.Append('\\', backslashes * 2).Append('"');
            return builder.ToString();
        }
    }
}
