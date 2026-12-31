/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */
module gx.util.array;

import std.algorithm;
import std.array;

/**
 * Removes all occurrences of the specified element from the array.
 *
 * A new array is assigned rather then changing the existing one in place, this is
 * important because arrays are often modified by an event handler while something
 * further up the call stack is still iterating over it.
 *
 * Params:
 *  array   = The array to remove the item from.
 *  element = The item to look for and remove.
 *
 * Adapted from grestful, modified to explicitly check index
 */
void remove(T)(ref T[] array, T element) {
    if (array.canFind(element)) {
        array = array.filter!(e => e != element).array;
    }
}

unittest {
    string[] test = ["test1", "test2", "test3"];

    remove(test, "test1");
    assert(test == ["test2", "test3"]);
    remove(test, "test4");
    assert(test == ["test2", "test3"]);

    // Removing while iterating visits every element
    string[] visited;
    foreach(item; test) {
        visited ~= item;
        remove(test, item);
    }
    assert(visited == ["test2", "test3"]);
    assert(test.length == 0);
}
