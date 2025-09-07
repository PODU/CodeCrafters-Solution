package main

const errUnsupportedVersion int16 = 35

type supportedAPI struct {
	key        int16
	minVersion int16
	maxVersion int16
}

var supportedAPIs = []supportedAPI{
	{apiProduce, 0, 11},
	{apiFetch, 0, 16},
	{apiVersions, 0, 4},
	{apiDescribeTopicPartitions, 0, 0},
}

// respondAPIVersions answers ApiVersions (key 18) with a version 4 body. A client
// asking in a version we don't speak still gets the full list, alongside the
// error, so it can retry in one we do.
func respondAPIVersions(req *request) []byte {
	errorCode := int16(0)
	if req.apiVersion < 0 || req.apiVersion > 4 {
		errorCode = errUnsupportedVersion
	}
	w := (&wireWriter{}).int16(errorCode).arrayLength(len(supportedAPIs))
	for _, api := range supportedAPIs {
		w.int16(api.key).int16(api.minVersion).int16(api.maxVersion).emptyTaggedFields()
	}
	return w.int32(0). // throttle_time_ms
				emptyTaggedFields().
				bytes()
}
