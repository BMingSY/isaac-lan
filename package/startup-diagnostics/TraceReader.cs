using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Xml;

public static class IsaacLanTraceReader
{
    private static readonly HashSet<string> ProcessFields = new HashSet<string> {
        "ProcessName", "ProcessId", "ProcessIndex", "ImagePath", "CreateTime"
    };
    private static readonly HashSet<string> EventFields = new HashSet<string> {
        "ProcessIndex", "Sequence", "Time_of_Day", "Process_Name", "PID", "Operation", "Path", "Result", "Detail"
    };
    private static readonly HashSet<string> FileOperations = new HashSet<string>(StringComparer.OrdinalIgnoreCase) {
        "CreateFile", "CloseFile", "WriteFile", "SetEndOfFileInformationFile", "SetAllocationInformationFile"
    };

    public static XmlDocument Read(string path)
    {
        var doc = new XmlDocument { XmlResolver = null };
        doc.LoadXml("<procmon><processlist/><eventlist/></procmon>");
        var processes = doc.DocumentElement["processlist"];
        var events = doc.DocumentElement["eventlist"];
        var settings = new XmlReaderSettings {
            DtdProcessing = DtdProcessing.Prohibit, XmlResolver = null, IgnoreWhitespace = true,
            IgnoreComments = true, IgnoreProcessingInstructions = true, MaxCharactersInDocument = 0
        };
        bool sawProcesses = false, sawEvents = false;
        long count = 0;
        using (var stream = File.OpenRead(path))
        using (var reader = XmlReader.Create(stream, settings))
        {
            reader.MoveToContent();
            if (!reader.IsStartElement("procmon")) throw new InvalidDataException("Procmon XML root is missing.");
            ForChildren(reader, delegate {
                if (reader.IsStartElement("processlist"))
                {
                    sawProcesses = true;
                    ForChildren(reader, delegate {
                        if (reader.IsStartElement("process")) ReadProcess(reader, processes);
                        else reader.Skip();
                    });
                }
                else if (reader.IsStartElement("eventlist"))
                {
                    sawEvents = true;
                    ForChildren(reader, delegate {
                        if (reader.IsStartElement("event")) { count++; ReadEvent(reader, events); }
                        else reader.Skip();
                    });
                }
                else reader.Skip();
            });
            if (reader.MoveToContent() != XmlNodeType.None)
                throw new InvalidDataException("Unexpected content after Procmon XML.");
        }
        if (!sawProcesses || !sawEvents) throw new InvalidDataException("Procmon XML processlist/eventlist is missing.");
        events.SetAttribute("total", count.ToString(CultureInfo.InvariantCulture));
        return doc;
    }

    // The callback consumes one element and leaves the reader at its next sibling.
    private static void ForChildren(XmlReader reader, Action consume)
    {
        bool empty = reader.IsEmptyElement;
        reader.ReadStartElement();
        if (empty) return;
        while (reader.MoveToContent() == XmlNodeType.Element) consume();
        reader.ReadEndElement();
    }

    private static void CopyField(XmlReader reader, XmlElement target)
    {
        var field = target.OwnerDocument.CreateElement(reader.Name);
        field.InnerText = reader.ReadElementContentAsString();
        target.AppendChild(field);
    }

    private static string Value(XmlElement row, string field)
    {
        var node = row[field];
        return node == null ? "" : node.InnerText;
    }

    private static bool Match(string a, string b)
    {
        return string.Equals(a, b, StringComparison.OrdinalIgnoreCase);
    }

    private static void ReadProcess(XmlReader reader, XmlElement list)
    {
        var row = list.OwnerDocument.CreateElement("process");
        ForChildren(reader, delegate {
            if (ProcessFields.Contains(reader.Name)) CopyField(reader, row);
            else reader.Skip(); // In particular, skip the complete inventory of every process's modules.
        });
        string name = Value(row, "ProcessName"), path = Value(row, "ImagePath");
        if (Match(name, "isaac-ng.exe")) list.AppendChild(row);
        if (Match(name, "wininit.exe") && path.EndsWith(@"\System32\wininit.exe", StringComparison.OrdinalIgnoreCase))
            list.SetAttribute("windowsRoot", path.Substring(0, path.Length - @"\System32\wininit.exe".Length));
    }

    private static void ReadEvent(XmlReader reader, XmlElement list)
    {
        var row = list.OwnerDocument.CreateElement("event");
        ForChildren(reader, delegate {
            if (EventFields.Contains(reader.Name)) CopyField(reader, row);
            else if (reader.IsStartElement("stack") && MayNeedStack(row)) ReadStack(reader, row);
            else reader.Skip();
        });
        string name = Value(row, "Process_Name"), op = Value(row, "Operation"), result = Value(row, "Result");
        string path = Value(row, "Path");
        int slash = path.LastIndexOf('\\');
        string file = path.Substring(slash + 1);
        bool game = Match(name, "isaac-ng.exe");
        bool success = Match(result, "SUCCESS");
        bool load = game && success && Match(op, "Load Image");
        bool marker = Match(file, "IsaacLanTrace.ready") && Match(name, "powershell.exe") &&
                      Match(op, "WriteFile") && success;
        bool dll = Match(file, "winmm.dll") || Match(file, "isaac_lan_probe.dll");
        bool fileChangeOrOpen = success && (FileOperations.Contains(op) ||
                        op.StartsWith("SetRenameInformation", StringComparison.OrdinalIgnoreCase) ||
                        op.StartsWith("SetDispositionInformation", StringComparison.OrdinalIgnoreCase));
        if (marker || (load && (Match(file, "isaac-ng.exe") || Match(file, "bootstp.dll") || Match(file, "language_unlocker.dll"))) ||
                (dll && (load || (game && (!success || Match(op, "QueryOpen") || Match(op, "CreateFileMapping"))) || fileChangeOrOpen)))
            list.AppendChild(row);
    }

    private static bool MayNeedStack(XmlElement row)
    {
        // Procmon normally writes the stack last. Absent fields may still follow in another export layout.
        string name = Value(row, "Process_Name"), op = Value(row, "Operation");
        return (name.Length == 0 || Match(name, "isaac-ng.exe")) && (op.Length == 0 || Match(op, "Load Image"));
    }

    private static void ReadStack(XmlReader reader, XmlElement row)
    {
        var stack = row.OwnerDocument.CreateElement("stack");
        var paths = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        ForChildren(reader, delegate {
            if (!reader.IsStartElement("frame")) { reader.Skip(); return; }
            string path = "";
            ForChildren(reader, delegate {
                if (reader.IsStartElement("path")) path = reader.ReadElementContentAsString();
                else reader.Skip();
            });
            if ((path.EndsWith(".dll", StringComparison.OrdinalIgnoreCase) ||
                 path.EndsWith(".exe", StringComparison.OrdinalIgnoreCase)) && paths.Add(path))
            {
                var frame = row.OwnerDocument.CreateElement("frame");
                var field = row.OwnerDocument.CreateElement("path");
                field.InnerText = path;
                frame.AppendChild(field);
                stack.AppendChild(frame);
            }
        });
        if (stack.HasChildNodes) row.AppendChild(stack);
    }
}
