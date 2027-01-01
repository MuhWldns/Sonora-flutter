# Konverter JavaBeans opsional milik Rhino hanya digunakan di JVM desktop.
# Batasi pengecualian pada referensi JavaToJSONConverters yang dilaporkan R8.
-dontwarn java.beans.BeanDescriptor
-dontwarn java.beans.BeanInfo
-dontwarn java.beans.IntrospectionException
-dontwarn java.beans.Introspector
-dontwarn java.beans.PropertyDescriptor
