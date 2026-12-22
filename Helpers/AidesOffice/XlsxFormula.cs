using System.Xml.Linq;

internal sealed partial class Xlsx
{
    // No cached input is ever a calculation operand. Unsupported expressions and their
    // dependants remain pending. Writes are required to be fully calculable.
    private sealed class UnsupportedFormula : Exception;
    private readonly HashSet<XElement> written = [];
    private readonly HashSet<XElement> active = [];

    private void Calculate()
    {
        pending = 0;
        foreach (var sheet in sheets.Values)
        {
            sheet.Values.Clear();
            foreach (var (p, cell) in sheet.Cells)
                if (cell.Element(S + "f") != null && Evaluate(sheet, p, 0) == null) pending++;
        }
    }

    private decimal? Evaluate(Sheet sheet, Point point, int depth)
    {
        Spend();
        if (depth > 96) throw new FormatLimitException();
        if (sheet.Values.TryGetValue(point, out var cached)) return cached;
        if (!sheet.Cells.TryGetValue(point, out var cell)) return 0;
        if (cell.Element(S + "f") is not { } formula)
        {
            if ((string?)cell.Attribute("t") is not (null or "n")) return null;
            return cell.Element(S + "v")?.Value is { Length: > 0 } n ? Number(n) : 0;
        }
        if (!active.Add(cell)) throw new InvalidDataException();
        decimal? result;
        try
        {
            if (formula.HasAttributes || formula.Value.Length > 512) throw new UnsupportedFormula();
            result = new Arithmetic(this, sheet, formula.Value).Parse(depth + 1);
        }
        catch (Exception e) when (e is UnsupportedFormula or ArithmeticException or FormatException)
        {
            if (written.Contains(cell)) throw new InvalidDataException();
            result = null;
        }
        finally { active.Remove(cell); }
        return sheet.Values[point] = result;
    }

    private sealed class Arithmetic(Xlsx book, Sheet sheet, string input)
    {
        private readonly string text = input.ToUpperInvariant();
        private int index;
        private char Current => index < text.Length ? text[index] : '\0';
        private void Skip() { while (Current == ' ') index++; }
        private bool Take(char ch)
        {
            Skip();
            if (Current != ch) return false;
            index++;
            return true;
        }

        internal decimal Parse(int depth)
        {
            book.Spend(text.Length);
            decimal value = Add(depth);
            Skip();
            if (index != text.Length) throw new UnsupportedFormula();
            return value;
        }

        private decimal Add(int depth)
        {
            decimal result = Multiply(depth);
            while (true)
            {
                if (Take('+')) result += Multiply(depth);
                else if (Take('-')) result -= Multiply(depth);
                else return result;
            }
        }

        private decimal Multiply(int depth)
        {
            decimal result = Atom(depth);
            while (true)
            {
                if (Take('*')) result *= Atom(depth);
                else if (Take('/')) result /= Atom(depth);
                else return result;
            }
        }

        private Point Reference()
        {
            Skip();
            int start = index;
            while (char.IsAsciiLetterUpper(Current)) index++;
            while (char.IsAsciiDigit(Current)) index++;
            try { return Point.Parse(text[start..index]); }
            catch (InvalidDataException) { throw new UnsupportedFormula(); }
        }

        private decimal Atom(int depth)
        {
            if (depth > 96) throw new FormatLimitException();
            if (Take('-')) return -Atom(depth + 1);
            if (Take('+')) return Atom(depth + 1);
            if (Take('('))
            {
                var result = Add(depth + 1);
                if (!Take(')')) throw new UnsupportedFormula();
                return result;
            }
            if (text.AsSpan(index).StartsWith("SUM("))
            {
                index += 4;
                var start = Reference();
                var end = Take(':') ? Reference() : start;
                if (!Take(')') || start.Row > end.Row || start.Col > end.Col) throw new UnsupportedFormula();
                decimal total = 0;
                foreach (var p in new Area(start, end).Points())
                    total += book.Evaluate(sheet, p, depth) ?? throw new UnsupportedFormula();
                return total;
            }
            if (char.IsAsciiLetterUpper(Current))
                return book.Evaluate(sheet, Reference(), depth) ?? throw new UnsupportedFormula();
            int first = index;
            while (char.IsAsciiDigit(Current) || Current == '.') index++;
            if (first == index) throw new UnsupportedFormula();
            return Number(text[first..index]);
        }
    }
}
