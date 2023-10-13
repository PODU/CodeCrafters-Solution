package main

import "slices"

// pubSub tracks who is listening on each channel, in the order they subscribed.
// Guarded by the database lock.
type pubSub struct {
	subscribers map[string][]*client
}

func newPubSub() *pubSub {
	return &pubSub{subscribers: map[string][]*client{}}
}

func (s *server) pubSubCommands() map[string]handler {
	return map[string]handler{
		"SUBSCRIBE":   s.subscribe,
		"UNSUBSCRIBE": s.unsubscribe,
		"PUBLISH":     s.publish,
	}
}

// subscribe sends one confirmation per channel, all back together.
func (s *server) subscribe(c *client, args []string) []byte {
	channels := args[1:]
	if len(channels) == 0 {
		panic(arityError{})
	}
	var confirmations [][]byte
	for _, channel := range channels {
		if !c.subscribedTo(channel) {
			c.channels = append(c.channels, channel)
		}
		if !slices.Contains(s.pubsub.subscribers[channel], c) {
			s.pubsub.subscribers[channel] = append(s.pubsub.subscribers[channel], c)
		}
		confirmations = append(confirmations, confirmation("subscribe", channel, c))
	}
	return concat(confirmations...)
}

func (s *server) unsubscribe(c *client, args []string) []byte {
	// With no channels named, it means every channel we're in.
	channels := args[1:]
	if len(channels) == 0 {
		channels = slices.Clone(c.channels)
	}
	if len(channels) == 0 {
		return array([][]byte{bulk("unsubscribe"), replyNullBulk, integer(0)})
	}
	var confirmations [][]byte
	for _, channel := range channels {
		s.pubsub.leave(c, channel)
		confirmations = append(confirmations, confirmation("unsubscribe", channel, c))
	}
	return concat(confirmations...)
}

func (s *server) publish(c *client, args []string) []byte {
	channel := arg(args, 1)
	listeners := s.pubsub.subscribers[channel]
	message := bulkArray([]string{"message", channel, arg(args, 2)})
	for _, listener := range listeners {
		listener.send(message)
	}
	return integer(int64(len(listeners)))
}

func (p *pubSub) unsubscribeAll(c *client) {
	for _, channel := range slices.Clone(c.channels) {
		p.leave(c, channel)
	}
}

func (p *pubSub) leave(c *client, channel string) {
	c.channels = slices.DeleteFunc(c.channels, func(ch string) bool { return ch == channel })
	listeners, ok := p.subscribers[channel]
	if !ok {
		return
	}
	listeners = slices.DeleteFunc(listeners, func(l *client) bool { return l == c })
	if len(listeners) == 0 {
		delete(p.subscribers, channel)
	} else {
		p.subscribers[channel] = listeners
	}
}

func confirmation(kind, channel string, c *client) []byte {
	return array([][]byte{bulk(kind), bulk(channel), integer(int64(len(c.channels)))})
}
