/// <summary>
/// One b-tree page. The page header comes first, then an array of 2-byte
/// pointers to the cells, which live at the far end of the page.
/// Page 1 is special: the 100-byte file header sits in front of its page header.
/// </summary>
internal sealed class Page
{
    public const int InteriorIndex = 0x02;
    public const int InteriorTable = 0x05;
    public const int LeafIndex = 0x0A;
    public const int LeafTable = 0x0D;

    public readonly int Number;
    public readonly byte[] Data;
    private readonly int header;

    public Page(int number, byte[] data)
    {
        Number = number;
        Data = data;
        header = number == 1 ? 100 : 0;
    }

    public int Type => Data[header];

    public bool IsLeaf => Type == LeafTable || Type == LeafIndex;

    public int CellCount => new Cursor(Data, header + 3).U16();

    /// <summary>Interior pages point at one more child than they have cells: the right-most one.</summary>
    public int RightMostPointer => new Cursor(Data, header + 8).U32();

    /// <summary>Where cell i starts, counted from the start of the page (even on page 1).</summary>
    public int CellOffset(int i)
    {
        int headerSize = IsLeaf ? 8 : 12;
        return new Cursor(Data, header + headerSize + 2 * i).U16();
    }

    public Cursor Cell(int i)
    {
        return new Cursor(Data, CellOffset(i));
    }
}
