using System.Xml.Linq;

internal sealed partial class Xlsx
{
    private static readonly XNamespace C = "http://schemas.openxmlformats.org/drawingml/2006/chart";
    private static readonly XNamespace A = "http://schemas.openxmlformats.org/drawingml/2006/main";
    private static readonly XNamespace D = "http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing";

    // Keep only live references, never stale cached category names or values.
    private static XElement ColumnChart(string title, string categories, string values)
    {
        static XElement Val(string tag, object value) => new(C + tag, new XAttribute("val", value));
        static XElement Axis(string tag, int id, int other, string position) =>
            new(C + tag, Val("axId", id),
                new XElement(C + "scaling", Val("orientation", "minMax")), Val("delete", 0),
                Val("axPos", position), Val("tickLblPos", "nextTo"), Val("crossAx", other), Val("crosses", "autoZero"));
        var heading = new XElement(C + "title", new XElement(C + "tx", new XElement(C + "rich",
            new XElement(A + "bodyPr"), new XElement(A + "lstStyle"),
            new XElement(A + "p", new XElement(A + "r", new XElement(A + "t", title))))));
        var series = new XElement(C + "ser", Val("idx", 0), Val("order", 0),
            new XElement(C + "cat", new XElement(C + "strRef", new XElement(C + "f", categories))),
            new XElement(C + "val", new XElement(C + "numRef", new XElement(C + "f", values))));
        var bars = new XElement(C + "barChart", Val("barDir", "col"), Val("grouping", "clustered"),
            series, Val("axId", 1), Val("axId", 2));
        var plot = new XElement(C + "plotArea", bars, Axis("catAx", 1, 2, "b"), Axis("valAx", 2, 1, "l"));
        return new XElement(C + "chartSpace", new XAttribute(XNamespace.Xmlns + "c", C.NamespaceName),
            new XAttribute(XNamespace.Xmlns + "a", A.NamespaceName), new XElement(C + "chart", heading, plot));
    }

    private static XElement Drawing(string id, int column)
    {
        var pos = new XElement(D + "from", new XElement(D + "col", column),
            new XElement(D + "colOff", 0), new XElement(D + "row", 1), new XElement(D + "rowOff", 0));
        var size = new XElement(D + "ext", new XAttribute("cx", 5486400), new XAttribute("cy", 3200400));
        var props = new XElement(D + "nvGraphicFramePr", new XElement(D + "cNvPr", new XAttribute("id", 1),
            new XAttribute("name", "Chart 1")), new XElement(D + "cNvGraphicFramePr"));
        var transform = new XElement(D + "xfrm",
            new XElement(A + "off", new XAttribute("x", 0), new XAttribute("y", 0)),
            new XElement(A + "ext", new XAttribute("cx", 0), new XAttribute("cy", 0)));
        var graphic = new XElement(A + "graphic", new XElement(A + "graphicData",
            new XAttribute("uri", C.NamespaceName), new XElement(C + "chart", new XAttribute(R + "id", id))));
        return new XElement(D + "wsDr", new XAttribute(XNamespace.Xmlns + "xdr", D.NamespaceName),
            new XAttribute(XNamespace.Xmlns + "a", A.NamespaceName), new XAttribute(XNamespace.Xmlns + "r", R.NamespaceName),
            new XElement(D + "oneCellAnchor", pos, size, new XElement(D + "graphicFrame", props, transform, graphic),
                new XElement(D + "clientData")));
    }

    private void Chart(Sheet sheet, Area area, string title)
    {
        if (!sheet.Path.StartsWith("xl/worksheets/") || sheet.Path[14..].Contains('/') ||
            sheet.Root.Element(S + "drawing") != null || area.End.Col != area.Start.Col + 1 || area.End.Col > 16370 ||
            area.End.Row - area.Start.Row >= 4096 || title.Length is 0 or > 128 || title.Any(char.IsControl))
            throw new InvalidDataException();
        Calculate();
        for (int i = area.Start.Row; i <= area.End.Row; i++)
        {
            Spend();
            var label = Read(sheet, new(i, area.Start.Col));
            var value = Read(sheet, new(i, area.End.Col));
            if (label.type != "text" || string.IsNullOrWhiteSpace(label.value) ||
                value.type is not ("money" or "number") || value.status == "pending") throw new InvalidDataException();
        }
        int n = 1;
        while (Exists($"xl/drawings/drawing{n}.xml") || Exists($"xl/charts/chart{n}.xml") ||
               Exists($"xl/drawings/_rels/drawing{n}.xml.rels")) n++;
        string first = Letters(area.Start.Col), second = Letters(area.End.Col);
        string Ref(string col) => $"'{sheet.Name.Replace("'", "''")}'!" +
            $"${col}${area.Start.Row}:${col}${area.End.Row}";
        CreatePart($"xl/charts/chart{n}.xml", ColumnChart(title, Ref(first), Ref(second)), "drawingml.chart+xml");
        string chart = Link($"xl/drawings/_rels/drawing{n}.xml.rels", "chart", $"../charts/chart{n}.xml");
        CreatePart($"xl/drawings/drawing{n}.xml", Drawing(chart, area.End.Col + 1), "drawing+xml");
        string id = Link($"xl/worksheets/_rels/{sheet.Path[14..]}.rels", "drawing", $"../drawings/drawing{n}.xml");
        var drawing = new XElement(S + "drawing", new XAttribute(R + "id", id));
        if (sheet.Root.Element(S + "extLst") is { } extensions) extensions.AddBeforeSelf(drawing);
        else sheet.Root.Add(drawing);
        changes.Add(new(sheet.Name, $"{area.Start}:{area.End}", "chart"));
    }
}
