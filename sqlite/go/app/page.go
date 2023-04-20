package main

const (
	interiorIndex = 0x02
	interiorTable = 0x05
	leafIndex     = 0x0A
	leafTable     = 0x0D
)

// page is one b-tree page. The page header comes first, then an array of 2-byte pointers
// to the cells, which live at the far end of the page.
// Page 1 is special: the 100-byte file header sits in front of its page header.
type page struct {
	number int
	data   []byte
	header int
}

func newPage(number int, data []byte) *page {
	header := 0
	if number == 1 {
		header = 100
	}
	return &page{number: number, data: data, header: header}
}

func (p *page) pageType() int {
	return int(p.data[p.header])
}

func (p *page) isLeaf() bool {
	return p.pageType() == leafTable || p.pageType() == leafIndex
}

func (p *page) isIndex() bool {
	return p.pageType() == interiorIndex || p.pageType() == leafIndex
}

func (p *page) cellCount() int {
	return (&cursor{p.data, p.header + 3}).u16()
}

// rightMostPointer is the extra child: interior pages point at one more child than they have cells.
func (p *page) rightMostPointer() int {
	return (&cursor{p.data, p.header + 8}).u32()
}

// cellOffset is where cell i starts, counted from the start of the page (even on page 1).
func (p *page) cellOffset(i int) int {
	headerSize := 12
	if p.isLeaf() {
		headerSize = 8
	}
	return (&cursor{p.data, p.header + headerSize + 2*i}).u16()
}

func (p *page) cell(i int) *cursor {
	return &cursor{p.data, p.cellOffset(i)}
}
