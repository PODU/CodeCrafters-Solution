package main

// cursor reads big-endian numbers and SQLite varints out of a byte slice, moving forward as it goes.
type cursor struct {
	data     []byte
	position int
}

func (c *cursor) u8() int {
	b := c.data[c.position]
	c.position++
	return int(b)
}

func (c *cursor) u16() int {
	return c.u8()<<8 | c.u8()
}

func (c *cursor) u32() int {
	return c.u16()<<16 | c.u16()
}

// signed reads a signed big-endian integer of 1 to 8 bytes, as used in records.
func (c *cursor) signed(bytes int) int64 {
	value := int64(int8(c.u8())) // the first byte keeps its sign
	for i := 1; i < bytes; i++ {
		value = value<<8 | int64(c.u8())
	}
	return value
}

// varint reads 1 to 9 bytes. Each of the first eight bytes gives 7 bits and uses its high
// bit to say "more follows". A ninth byte, if there is one, gives all 8 of its bits.
func (c *cursor) varint() int64 {
	var value int64
	for i := 0; i < 8; i++ {
		b := c.u8()
		value = value<<7 | int64(b&0x7F)
		if b&0x80 == 0 {
			return value
		}
	}
	return value<<8 | int64(c.u8())
}

// take returns the next length bytes. They share memory with the page, which is never changed.
func (c *cursor) take(length int) []byte {
	bytes := c.data[c.position : c.position+length : c.position+length]
	c.position += length
	return bytes
}
