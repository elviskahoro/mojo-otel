"""Arrow schema model: Field (with nested children) and Schema."""

from std.memory import ArcPointer

comptime K_INT = 1
comptime K_FLOAT64 = 2
comptime K_BOOL = 3
comptime K_UTF8 = 4
comptime K_BINARY = 5
comptime K_FIXED_BINARY = 6
comptime K_TIMESTAMP = 7
comptime K_DURATION = 8
comptime K_STRUCT = 9
comptime K_LIST = 10
comptime K_DENSE_UNION = 11
comptime K_FLOAT32 = 12

comptime UNIT_SECOND = 0
comptime UNIT_MILLI = 1
comptime UNIT_MICRO = 2
comptime UNIT_NANO = 3


struct Field(Copyable, Movable):
    """One Arrow field. `dict_id >= 0` makes it dictionary-encoded: `kind` is
    then the value type (K_UTF8 / K_BINARY) and `index_bits` the unsigned index
    width (8 or 16)."""

    var name: String
    var nullable: Bool
    var kind: Int
    var bits: Int
    var signed: Bool
    var unit: Int
    var tz: String
    var byte_width: Int
    var dict_id: Int
    var index_bits: Int
    var index_signed: Bool  # reader: dictionary index type is signed
    var children: List[ArcPointer[Field]]
    var union_ids: List[Int]
    var meta_keys: List[String]
    var meta_vals: List[String]

    def __init__(out self, name: String, kind: Int, nullable: Bool = True):
        self.name = name
        self.nullable = nullable
        self.kind = kind
        self.bits = 0
        self.signed = False
        self.unit = UNIT_NANO
        self.tz = String("")
        self.byte_width = 0
        self.dict_id = -1
        self.index_bits = 0
        self.index_signed = False
        self.children = List[ArcPointer[Field]]()
        self.union_ids = List[Int]()
        self.meta_keys = List[String]()
        self.meta_vals = List[String]()

    def add_metadata(mut self, key: String, value: String):
        self.meta_keys.append(key)
        self.meta_vals.append(value)

    def is_dictionary(self) -> Bool:
        return self.dict_id >= 0


def int_field(name: String, bits: Int, signed: Bool, nullable: Bool = True) -> Field:
    var f = Field(name, K_INT, nullable)
    f.bits = bits
    f.signed = signed
    return f^


def float64_field(name: String, nullable: Bool = True) -> Field:
    return Field(name, K_FLOAT64, nullable)


def float32_field(name: String, nullable: Bool = True) -> Field:
    return Field(name, K_FLOAT32, nullable)


def bool_field(name: String, nullable: Bool = True) -> Field:
    return Field(name, K_BOOL, nullable)


def utf8_field(name: String, nullable: Bool = True) -> Field:
    return Field(name, K_UTF8, nullable)


def binary_field(name: String, nullable: Bool = True) -> Field:
    return Field(name, K_BINARY, nullable)


def fixed_binary_field(name: String, byte_width: Int, nullable: Bool = True) -> Field:
    var f = Field(name, K_FIXED_BINARY, nullable)
    f.byte_width = byte_width
    return f^


def timestamp_field(
    name: String,
    unit: Int = UNIT_NANO,
    tz: String = "UTC",
    nullable: Bool = True,
) -> Field:
    var f = Field(name, K_TIMESTAMP, nullable)
    f.unit = unit
    f.tz = tz
    return f^


def duration_field(name: String, unit: Int = UNIT_NANO, nullable: Bool = True) -> Field:
    var f = Field(name, K_DURATION, nullable)
    f.unit = unit
    return f^


def dict_field(
    name: String,
    dict_id: Int,
    value_is_string: Bool,
    index_bits: Int,
    nullable: Bool = True,
) -> Field:
    var k = K_UTF8
    if not value_is_string:
        k = K_BINARY
    var f = Field(name, k, nullable)
    f.dict_id = dict_id
    f.index_bits = index_bits
    return f^


def dict_int_field(
    name: String,
    dict_id: Int,
    value_bits: Int,
    value_signed: Bool,
    index_bits: Int,
    nullable: Bool = True,
) -> Field:
    """Dictionary<UIntN, Int32/Int64/..> field: values are integers."""
    var f = Field(name, K_INT, nullable)
    f.bits = value_bits
    f.signed = value_signed
    f.dict_id = dict_id
    f.index_bits = index_bits
    return f^


def struct_field(
    name: String, var children: List[Field], nullable: Bool = True
) -> Field:
    var f = Field(name, K_STRUCT, nullable)
    for i in range(len(children)):
        f.children.append(ArcPointer(children[i].copy()))
    return f^


def list_field(name: String, var item: Field, nullable: Bool = True) -> Field:
    var f = Field(name, K_LIST, nullable)
    f.children.append(ArcPointer(item^))
    return f^


def dense_union_field(
    name: String,
    var children: List[Field],
    var type_ids: List[Int],
    nullable: Bool = True,
) -> Field:
    var f = Field(name, K_DENSE_UNION, nullable)
    for i in range(len(children)):
        f.children.append(ArcPointer(children[i].copy()))
    f.union_ids = type_ids^
    return f^


struct Schema(Copyable, Movable):
    var fields: List[Field]
    var meta_keys: List[String]
    var meta_vals: List[String]

    def __init__(out self):
        self.fields = List[Field]()
        self.meta_keys = List[String]()
        self.meta_vals = List[String]()

    def add_field(mut self, var f: Field):
        self.fields.append(f^)

    def add_metadata(mut self, key: String, value: String):
        self.meta_keys.append(key)
        self.meta_vals.append(value)
