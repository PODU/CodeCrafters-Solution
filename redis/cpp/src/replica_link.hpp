#pragma once

#include <string>

class Commands;

/**
 * The replica's side: connect to the master, do the handshake, load its
 * snapshot, then apply whatever it sends. Runs until the master goes away.
 */
void runReplicaLink(const std::string& masterHost, int masterPort, int ourPort, Commands& commands);
